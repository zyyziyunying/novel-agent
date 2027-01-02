"""Read-only H8-D1 acceptance. No Dart execution or model calls."""
import argparse
from collections import Counter, defaultdict
import gzip
import hashlib
import json
from pathlib import Path
import subprocess
import sys

if not __debug__:
    raise RuntimeError('H8-D1 verification requires assertions')

import firstcheck
import secondcheck
import thirdcheck
import wirecheck
import regress

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
sys.path.insert(0, str(ROOT / 'agent/tool'))
import h8d1


def distinct(pairs):
    result = dict(pairs)
    assert len(pairs) == len(result), 'duplicate field'
    return result


def parse(raw):
    return [json.loads(line, object_pairs_hook=distinct) for line in raw.splitlines()]


def read(key, data=None):
    if data:
        return parse((data / (key + '.jsonl')).read_bytes())
    return parse(gzip.decompress((HERE / (key + '.jsonl.gz')).read_bytes()))


def review(first):
    def load(name):
        return parse((HERE / 'review' / (name + '.jsonl')).read_bytes())

    def by_name(name):
        rows = load(name)
        index = {r['case']: r for r in rows}
        assert len(index) == len(rows) == 30 and not any(r['automatic'] for r in rows)
        assert sum(r.get('exit') == -9 for r in rows) == 5
        return index

    early, prior, final = map(by_name, ('early', 'clock-prior', 'final'))
    assert early.keys() == prior.keys() == final.keys()
    assert {k for k in final if final[k] != prior[k]} == {'reserve-clock', 'publish-clock'}
    neutral = ['只据所指原句，哪些事实有依据，哪些仍有疑问？', '列出依据和缺口后停止。', 2]
    for k in ('cut-question', 'cut-stop', 'cut-selection'):
        assert early[k]['report'] == 'ready'
        assert final[k]['create'] == 'privateMaterial' and final[k]['calls'] == 2
        assert final[k]['phase'] == 'failed' and not final[k]['jobs']
    for k in ('cut-normal', 'cut-short', 'cut-partial', 'cut-control', 'cut-descriptor', 'cut-missing'):
        assert final[k]['delivered'] == neutral and early[k]['delivered'] != neutral
        assert final[k]['report'] == ('methodUnavailable' if k == 'cut-missing' else 'ready')
        assert final[k]['methods'] == ([] if k == 'cut-descriptor' else final['cut-normal']['methods'])
    assert early['cut-descriptor']['methods'][0]['use'] == '主创私记'
    assert final['cut-normal']['methods'][0]['view'] == 'scoped'
    assert early['earlier-word']['create'] == final['earlier-safe']['create'] == 'ready'
    assert final['earlier-word']['create'] == 'draft_conflict'
    for k, expected in [('live', 'ready'), ('before', 'absent'), ('stop', 'historical'),
                        ('revoke', 'historical'), ('conflict', 'checkpoint_busy')]:
        r = final['named-' + k]
        assert r['exit'] == -9 and r['hook'] == ('event' if k == 'before' else 'journal') + '/method'
        assert r['repeat'] == expected and r['calls'] == r['totals']['paid'] == 0
        assert r['budget']['tools'] == (12 if k == 'before' else 11)
        assert r['owner'] == (k in ('live', 'before'))
        if k in ('stop', 'revoke'):
            assert early['named-' + k]['repeat'] == 'checkpoint_busy' and r['recover'] == 'draft_conflict'
        if k == 'conflict':
            assert r['recover'] == 'checkpoint_conflict' and '另一次回答' in r['dialog']
            assert early['named-conflict']['dialog'] == '[]'
    assert final['active']['branch'] == early['reselect']['branch'] == 'request_limit'
    assert final['active']['attemptsB'] == 0 and final['active']['phase'] == 'answered'
    assert final['reselect']['branch'] == 'answered' and final['reselect']['attemptsB'] == 1
    assert final['release']['blocked'] == 'request_limit' and early['release']['claim'] == 'checkpoint_busy'
    assert final['release']['claim'] == 'ready' and final['release']['finish'] == 'answered'
    assert early['own-stop']['stop'] == 'stopped' and final['own-stop']['stop'] == 'invalidReport'
    assert early['own-wait']['stop'] == 'format' and final['own-wait']['stop'] == 'stopped'
    assert early['own-cost']['ask'] == 'waiting' and final['own-cost']['ask'] == 'finishReserve'
    assert final['external']['forced'] == 'draft_conflict'
    assert early['delivery-clock']['premature'] == 'answered'
    for k in ('reserve-clock', 'settle-clock', 'delivery-clock', 'publish-clock'):
        r = final[k]
        assert early[k]['recover'] == 'checkpoint_busy' and r['error'] == 'expired'
        assert r['premature'] == 'checkpoint_busy' and r['recover'] == r['repeat'] == 'ready'
        assert r['phase'] == 'answered' and r['calls'] == 1 and r['entered'] == 3
        assert r['cursor'] == r['linked'] and r['jobs'] == {'r1': 'consumed'}
        assert r['totals'] == dict(activeMs=0, waitMs=0, paid=23389, requests=4,
                                   reserved=0, unknownCost=0, feeLeft=222371)
    assert prior['reserve-clock']['totals']['reserved'] == 9519
    assert final['reserve-clock']['released'] is True
    assert final['reserve-clock']['afterRelease'] == dict(
        activeMs=0, waitMs=0, paid=7066, requests=1, reserved=0, unknownCost=0, feeLeft=238694)
    for i, k in enumerate(('register', 'accept', 'ok'), 1):
        r = final['transaction-' + k]
        assert r['valid'] == (i != 1) and r['before'] == 1 and r['after'] == i
        assert r['register'] == ('draft_conflict' if i == 1 else 'ok')
        assert r.get('accept') == [None, 'draft_conflict', 'ok'][i-1]
        assert (r['head'], r['covered']) == (('v101', 101) if i < 3 else ('version-3', 100))

    # Two early development counterexamples, outside the registered runs.
    old = load('blind-initial')
    assert [r['id'] for r in old] == ['D03-01', 'D03-03']
    assert len({f['wire'] for r in old for f in r['frames'] if f['run'] != 'lead'}) == 2
    a, b = load('policy-initial')
    assert a['frames'][1]['wire'] == b['frames'][1]['wire'] and a['decisions'][1] != b['decisions'][1]
    now = {r['id']: r for r in first if r['round'] == 1}
    assert now[a['id']]['frames'][1]['wire'] != now[b['id']]['frames'][1]['wire']
    print('PASS independent review 30 x 3 builds, 4 earlier rows, 15 separate kills')


def measure(rows):
    stats, actions, cuts = Counter(), Counter(), Counter()
    costs = defaultdict(Counter)
    for row in rows:
        if row['id'].startswith('D12'):
            cuts[row['end']['phase']] += 1
        for s, _, _ in wirecheck._sessions(row):
            stats['sessions'] += 1
            budget = s['budget']
            assert budget['paid'] == sum(f['inner'] + 4*f['output'] for f in s['frames'])
            assert budget['reserved'] == 0
            stats['unknownCost'] += budget['unknownCost']
            stats['unknown'] += int(budget['unknownCost'] > 0)
            events = s['events']
            for index, event in enumerate(events):
                d, kind = event['data'], event['kind']
                if kind == 'reserve':
                    if events[index+1]['kind'] == 'release' or (
                            row['id'] == 'D12-08' and index+2 == len(events)):
                        continue
                    stats['callbacks'] += 1
                    stats['callbackInner'] += d['inner']
                    stats['callbackOuter'] += d['units']
                    stats[d['origin']] += 1
                    stats['maxInner'] = max(stats['maxInner'], d['inner'])
                    stats['maxOuter'] = max(stats['maxOuter'], d['units'])
                elif kind in ('method', 'settle'):
                    decision = d['decision']
                    key = decision.get('name', decision['kind'])
                    if key == 'skill':
                        key += '/' + ('author' if kind == 'method' else
                                      'lead' if event['run'] == 'lead' else 'child')
                    if key == 'spawn':
                        key += '/' + decision['args']['mode']
                    actions[key] += 1
                elif kind == 'late':
                    stats['late'] += 1
            for f in s['frames']:
                paid = f['inner'] + 4*f['output']
                stats[f['status']] += 1
                stats['paid'] += paid
                stats['paidInner'] += f['inner']
                stats['paidOutput'] += f['output']
                bucket = costs[row['id'][:3]]
                bucket['billed'] += 1
                bucket['paid'] += paid
                bucket['inner'] += f['inner']
    assert cuts == dict(done=48, unknown=18, answered=6)
    assert stats['callbacks'] + 3 == stats['settle'] + stats['invalid'] + stats['unknown']
    examples = {}
    for row in rows:
        if row['round'] == 1 and row['id'] in (
                'D01-01', 'D02-01', 'D02-02', 'D02-03', 'D03-01', 'D03-05', 'D03-09',
                'D04-01', 'D04-02', 'D04-03', 'D04-04', 'D04-05', 'D04-06'):
            examples[row['id']] = dict(decisions=len(row['frames']), paid=row['budget']['paid'],
                                       inner=sum(f['inner'] for f in row['frames']))
    return dict(actual=stats, actions=actions, billedByGroup=costs, examples=examples, kills=cuts)


def probes(data=None):
    h8d1.check_plan()
    plan = json.loads((HERE / 'cases.json').read_bytes())
    before, first, second, third = (read(k, data) for k in ('before', 'first', 'second', 'third'))
    assert firstcheck.verify(before, before=True) == plan['baseline'] == 36
    assert firstcheck.verify(first) == 192
    secondcheck.verify(second)
    assert thirdcheck.verify(third) == dict(records=192, kills=72)
    rows = first + second + third
    assert len(rows) == plan['candidate'] == 576 and plan['rounds'] == 3
    assert {(r['id'], r['round']) for r in rows} == {
        (f'D{g:02d}-{i:02d}', n) for g, size in enumerate(plan['counts'], 1)
        for i in range(1, size+1) for n in range(1, 4)}
    summary = measure(rows)
    baseline = {r['id']: r for r in before if r['round'] == 1}
    common = {r['id']: r for r in first if r['round'] == 1 and r['id'] in baseline}
    def cost(r):
        return dict(callbacks=len(r['views']), inner=sum(f['inner'] for f in r['frames']),
                    paid=r['budget']['paid'], phase=r['phase'], error=r['error'])
    summary['common'] = {k: {'r4': cost(baseline[k]), 'd1': cost(common[k])} for k in baseline}
    for k in ('D01-01', 'D01-02', 'D01-03'):
        a, b = baseline[k], common[k]
        assert a['decisions'] == b['decisions']
        assert len(a['views']) == len(b['views'])
        assert all(new['inner']-old['inner'] == 389 for old, new in zip(a['frames'], b['frames']))

    summary['wire'] = wirecheck.verify(first, second, third)
    assert summary['wire']['callbacks'] == summary['actual']['callbacks']
    print('PASS 36 R4 + 576 D1 = 612 total, 192 branches x 3, 72 kills', flush=True)
    review(first)
    return summary


def frozen():
    r4 = regress.R4
    lines = (r4 / 'SHA256SUMS').read_text().splitlines()
    assert len(lines) == 102
    for line in lines:
        want, name = line.split(None, 1)
        assert hashlib.sha256((ROOT / name).read_bytes()).hexdigest() == want, name
    subprocess.run([sys.executable, '-B', '-c', 'import frozen; frozen.check()'],
                   cwd=r4, check=True, stdin=subprocess.DEVNULL)
    print('PASS 22 historical manifests / 525 digests', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--data', type=Path, help='Folder with four uncompressed D1 .jsonl files')
    parser.add_argument('--probes-only', action='store_true')
    parser.add_argument('--detail', action='store_true')
    options = parser.parse_args()
    metrics = probes(options.data)
    assert metrics == json.loads((HERE / 'metrics.json').read_bytes(), object_pairs_hook=distinct)
    print(json.dumps(metrics if options.detail else metrics['actual'], sort_keys=True), flush=True)
    if not options.probes_only:
        frozen()
        regress.verify()
