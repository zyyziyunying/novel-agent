"""Verify the isolated R3 comparison and prior gates without opening a work DB."""
import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path
import subprocess
import sys

import historycheck
import roundcheck
import timecheck

if not __debug__:
    raise RuntimeError('Assertions required')

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
R2 = HERE.parent / '2027-01-01-h8-r2'
H85 = HERE.parent / '2026-12-31-h85'
GROUPS = dict(round=roundcheck, history=historycheck, time=timecheck)
EXTRA = dict(round=['X01', 'X02'], history=['X03', 'X04', 'X05', 'X06'], time=['X07', 'X08'])


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


assert digest(HERE / 'cases.json') == '7f6358cd35d905b0ab0611df5f77022d2d8be930db10e227aec3a4bb044d384d'
PLAN = json.loads((HERE / 'cases.json').read_bytes())
assert digest(R2 / 'SHA256SUMS') == PLAN['r2']


def unique(pairs):
    obj = dict(pairs)
    assert len(pairs) == len(obj), 'duplicate JSON key'
    return obj


def read(path):
    return [json.loads(line, object_pairs_hook=unique) for line in path.read_bytes().splitlines()]


def arm(folder, fixed):
    prefix = 'after-' if fixed else 'before-'
    return {g: read(folder / (prefix + g + '.jsonl')) for g in GROUPS}


def matrix(groups, fixed):
    side = 'after' if fixed else 'before'
    assert groups.keys() == GROUPS.keys()
    kills = 0
    for group, rows in groups.items():
        ids = [*PLAN[group], *(EXTRA[group] if fixed else [])]
        assert Counter((row['id'], row['sample']) for row in rows) == Counter(
            (case, rep) for case in ids for rep in range(PLAN['rounds']))
        seen = {}
        for r in rows:
            assert type(r['sample']) is int and r['automatic'] == 0
            obs = json.dumps({k: v for k, v in r.items() if k != 'sample'}, sort_keys=True, allow_nan=False)
            assert seen.setdefault(r['id'], obs) == obs
            assert all(c['exit'] == -9 and c['hook'] for c in r['cuts'])
            kills += len(r['cuts'])
            if r['id'] in EXTRA[group]:
                assert any(c['hook'] == PLAN['afterOnly'][r['id']] for c in r['cuts'])
    assert kills == (207 if fixed else 174)
    assert sum(map(len, groups.values())) == PLAN[side]


def verify(groups, fixed):
    matrix(groups, fixed)
    stats = {g: GROUPS[g].verify(rows, fixed) for g, rows in groups.items()}
    failures = Counter()
    for r in sum(groups.values(), []):
        case = r['id']
        if case in PLAN['originalFailures']:
            failed = (r['observed']['restore'] == 'expired' if case == 'A01' else
                      r['observed']['allocations'][-1]['result'] == 'request_limit' if case == 'A10' else
                      r['replay'].get('blocked') == 'checkpoint_busy')
            if failed:
                failures[case] += 1
        if case in PLAN['timingObservations']:
            last = 'late' if fixed else 'sent' if case == 'C19' else 'settle'
            assert r['events'][-1][0] == last
    assert failures == Counter([] if fixed else PLAN['originalFailures'] * 3)
    return dict(stats, originalFailures=sum(failures.values()))


def probes(folder):
    for fixed in (False, True):
        print('after' if fixed else 'before', json.dumps(verify(arm(folder, fixed), fixed)))
    print('PASS 100 common x 3 each + 8 new x 3 = 300 before, 324 after, 624 total')


def review(folder):
    import supplementcheck
    import publicationcheck
    for module in (supplementcheck, publicationcheck):
        group = module.__name__.removesuffix('check')
        for version in ('first', 'final'):
            rows = read(folder / 'review' / f'{version}-{group}.jsonl')
            print('PASS independent', group, version, module.verify(rows, version == 'final'))


def regression(folder, detail):
    # Original R1 and R2 comparison data never move. Run unmodified gates
    # in a separate interpreter to isolate equally named Python modules.
    for line in (R2 / 'SHA256SUMS').read_text().splitlines():
        want, file = line.split(None, 1)
        assert digest(ROOT / file) == want, file
    r1 = R2.parent / '2027-01-01-h8-r1'
    for name in ['clocks', 'answers', 'reserves', 'sibling', 'history', 'edges']:
        file = 'after-' + name + '.jsonl'
        assert digest(folder / 'r1' / file) == digest(R2 / 'r1' / file) == digest(r1 / file), file
    for name in ['time', 'cancel', 'history', 'round', 'cross']:
        old = {'round': 'review/after-round', 'cross': 'review/cross'}.get(name, 'after-' + name)
        assert digest(folder / 'r2' / (name + '.jsonl')) == digest(R2 / (old + '.jsonl')), name
    print('PASS byte comparison on 99+7 R1 and 144+11 R2 records', flush=True)
    subprocess.run([sys.executable, '-B', R2 / 'verify.py', '--probes-only'], cwd=ROOT, check=True)
    data = folder / 'regression'
    assert sum(len(f.read_bytes().splitlines()) for f in data.glob('*.jsonl')) == 816
    subprocess.run([sys.executable, '-B', H85 / 'verify.py', '--data', data.resolve(),
                    *(['--detail'] if detail else [])], cwd=ROOT, check=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--data', type=Path, default=HERE)
    parser.add_argument('--probes-only', action='store_true')
    parser.add_argument('--detail', action='store_true')
    args = parser.parse_args()
    probes(args.data)
    if not args.probes_only:
        review(args.data)
        regression(args.data, args.detail)
