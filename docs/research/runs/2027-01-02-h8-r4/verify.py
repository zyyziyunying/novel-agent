"""Read-only verification. The Dart runner is not imported or executed."""
import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path
import subprocess
import sys

import accesscheck
import clockcheck
import crosscheck
import crosscost
import frozen
import historycheck

if not __debug__:
    raise RuntimeError('Assertions required')

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
R3 = HERE.parent / '2027-01-01-h8-r3'
H85 = HERE.parent / '2026-12-31-h85'
CHECK = dict(access=accesscheck, history=historycheck, clock=clockcheck, cross=crosscheck)
NAMES = dict(A=36, B=32, C=36, D=72, E=16, X=12)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def unique(pairs):
    obj = dict(pairs)
    assert len(obj) == len(pairs), 'duplicate JSON key'
    return obj


def parse(raw):
    return json.loads(raw, object_pairs_hook=unique,
                      parse_constant=lambda s: sys.exit('non-finite value ' + s))


def read(path):
    return [parse(line) for line in path.read_bytes().splitlines()]


def check_plan():
    assert digest(HERE / 'cases.json') == 'e7e3ce00d8e7d83b5af5ce41e458e2920fef9a6b13d863b8c752711298ad3a82'
    assert digest(HERE / 'hosts.json') == '92ae4c6a5cf82c4e8930e461cf9a8a97db7f68bdf5a30be22b038af05bd23216'
    plan = parse((HERE / 'cases.json').read_bytes())
    assert digest(R3 / 'SHA256SUMS') == plan['r3']
    for file, want in plan['audit'].items():
        assert digest(HERE / 'review' / file) == want
    for group, want in plan['groups'].items():
        assert digest(HERE / (group + '.json')) == want
    names = [k for g in CHECK for k in cases(g, True)]
    assert names == [f'{p}{i:02}' for p, n in NAMES.items() for i in range(1, n+1)]
    assert plan['common'] == len(names) - plan['extra'] == 192
    assert plan['rounds'] == 3 and plan['before'] == 576 and plan['after'] == 612
    assert plan['regression'] == 1420


def cases(group, fixed):
    data = parse((HERE / (group + '.json')).read_bytes())
    return [key for key in data if fixed or key[0] != 'X']


def coverage(group, rows, fixed):
    assert Counter((r['id'], r['sample']) for r in rows) == Counter(
        (key, j) for key in cases(group, fixed) for j in (1, 2, 3))
    stable = {}
    for r in rows:
        assert type(r['sample']) is int and type(r['automatic']) is int and r['automatic'] == 0
        assert all(c['exit'] == -9 and c['hook'] for c in r['cuts'])
        signature = json.dumps({k: v for k, v in r.items() if k != 'sample'}, sort_keys=True)
        assert stable.setdefault(r['id'], signature) == signature, r['id']
    return sum(len(r['cuts']) for r in rows)


def arm(folder, fixed):
    prefix = 'after-' if fixed else 'before-'
    return {g: read(folder / (prefix + g + '.jsonl')) for g in CHECK}


def verify(groups, fixed):
    assert groups.keys() == CHECK.keys()
    rows = sum(groups.values(), [])
    assert len(rows) == (612 if fixed else 576)
    stats = {}
    for g, module in CHECK.items():
        kills = coverage(g, groups[g], fixed)
        assert kills == dict(history=216, cross=108 if fixed else 36).get(g, 0)
        values = module.verify(groups[g], fixed)
        stats[g] = dict(records=len(groups[g]), kills=kills, **{
            k: v for k, v in (values or {}).items() if k not in ('records', 'kills')})
    stats['cross'].update(crosscost.verify(groups['cross'], fixed))
    # The first recovery is observed before the old request can repair itself.
    by_id = {r['id']: r for r in rows if r['sample'] == 1}
    original = {
        'visibility': ['A01', 'A05', 'A09', 'A13'],
        'sibling': ['B05', 'B06', 'B09', 'B10', 'B30', 'B32'],
        'reply': ['C06', 'C07', 'C08', 'C26'],
        'cancel': ['C14', 'C15', 'C16', 'C28', 'C31', 'C32'],
    }
    for field, keys in original.items():
        def failed(r):
            if field == 'visibility':
                return 'visibility' in r['steps']
            if field == 'cancel':
                return 'cancel' in r['after']['pending']
            return r['replay'].get('error') == 'checkpoint_busy'
        assert all(failed(by_id[key]) != fixed for key in keys)
    stats['originalObservations'] = {k: 0 if fixed else len(v)*3 for k, v in original.items()}
    return stats


def scope(rows, version):
    assert len(rows) == 44 and all(r['automatic'] == 0 for r in rows)
    first = version == 'first-'
    personal = rows[:4]
    for i, r in enumerate(personal):
        assert r['mode'] == 'personal' + ('-ticket' if i >= 2 else '') + ('-noise' if i % 2 else '')
        assert r['flow'] == ['ready', 'ready', 'done'] and r['calls'] == 2
        assert r['valid'] and not r['accepted']['reused']
        assert len(r['hash']) == 64 and all(c in '0123456789abcdef' for c in r['hash'])
        assert '水鸟' not in json.dumps(r, ensure_ascii=False)
        hit = r['history'][0]['observation']['matches'][0]
        assert hit['observer'] == '林舟' and hit['version'] == r['cited'][0]['version']
        if first and i < 2:
            assert hit['version'].startswith('node-') and hit['version'].endswith(f'/{i}')
        else:
            quote_hash = hashlib.sha256(json.dumps(hit['quote'], ensure_ascii=False).encode()).hexdigest()
            assert hit['version'] == 'v2/' + quote_hash
    for i in (0, 2):
        for field in ('hash', 'history', 'cited'):
            assert (personal[i][field] == personal[i+1][field]) == (i == 2 or not first)
    stages = ['none', 'recover', 'delivery', 'register', 'accept', 'unrelated', 'otherRecover', 'otherDelivery']
    for r, (stage, ticket) in zip(rows[4:20], [(s, t) for s in stages for t in (False, True)], strict=True):
        assert r['ticket'] == ticket and r['at'] == stage and r['read'] == 'ready'
        disputed = stage in stages[1:5]
        assert r['open'] == int(disputed)
        error = 'draft_conflict' if disputed and (ticket or not first) else None
        if version == 'middle-' and not ticket:
            error = dict(otherRecover='checkpoint_conflict', otherDelivery='visibility').get(stage, error)
        assert r.get('error') == error
        assert r['head'] == ('v101' if error else 'version-2')
        assert ('accept' in r) == (error is None)
    grid = [(p, op, toggled) for p in ('active', 'waiting', 'done', 'answered')
            for op in ('add', 'retry', 'correct') for toggled in (False, True)]
    for r, (state, op, toggled) in zip(rows[20:], grid, strict=True):
        assert (r['prior'], r['op'], r['toggled']) == (state, op, toggled)
        assert r['status'] == ('draft_conflict' if toggled else None)
        reject = toggled and (not first or op != 'correct' and state in ('active', 'waiting'))
        if reject:
            assert r['error'] == 'draft_conflict' and 'after' not in r and r['rev'] == 0
        else:
            assert r['rev'] == 2 and r['newRead'] == 'ready' and r['newDraft'] == 'done' and 'accept' in r
            assert r['after'] == 2 * toggled and r['inherited'] == ['edit', 'read']


def review(folder):
    import ledgerreview
    data = folder / 'review'
    first = read(data / 'access-first-extra.jsonl')
    final = read(data / 'access-extra.jsonl')
    accesscheck.extra(final)
    assert first[-1]['scope'] == dict(kind='prose', first=2, last=2, until=100)
    first[-1]['scope'] = final[-1]['scope']
    assert first == final
    for version in ('first-', 'middle-', ''):
        scope(read(data / (version + 'scope.jsonl')), version)
    for prefix in ('first-', ''):
        ledgerreview.verify(*(read(data / (prefix + k + '.jsonl'))
                              for k in ('ledger', 'boundaries', 'single')), fixed=not prefix)
    print('PASS review: 80 observations per arm + 44 intermediate scope checks')


def regression(folder, detail=False):
    frozen.check()
    # Without timing columns the prior repair records must match byte for byte.
    for i, count in enumerate((106, 155, 343), 1):
        path = 'r' + str(i)
        pairs = {f.name: f for f in (R3 / path).glob('*.jsonl')} if i < 3 else {
            **{g + '.jsonl': R3 / ('after-' + g + '.jsonl') for g in ['round', 'history', 'time']},
            **{g + '.jsonl': R3 / 'review' / ('final-' + g + '.jsonl')
               for g in ['supplement', 'publication']}}
        assert set(pairs) == {f.name for f in (folder / path).glob('*.jsonl')}
        assert sum(len(read(f)) for f in pairs.values()) == count
        for name, expected in pairs.items():
            assert digest(folder / path / name) == digest(expected), (path, name)
    data = folder / 'regression'
    assert sum(len(read(f)) for f in data.glob('*.jsonl')) == 816
    subprocess.run([sys.executable, '-B', H85 / 'verify.py', '--data', data.resolve(),
                    *(['--detail'] if detail else [])], cwd=ROOT, check=True)
    print('PASS 106 + 155 + 343 + 816 = 1420')


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--data', type=Path, default=HERE)
    p.add_argument('--detail', action='store_true')
    p.add_argument('--probes-only', action='store_true')
    args = p.parse_args()
    check_plan()
    for fixed in (False, True):
        print('after' if fixed else 'before', json.dumps(verify(arm(args.data, fixed), fixed)))
    print('PASS 576 before + 612 after = 1188 total')
    if not args.probes_only:
        review(args.data)
        regression(args.data, args.detail)
