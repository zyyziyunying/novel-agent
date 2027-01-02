"""Recompute the offline S1 checks from the archived rows or a new run."""
import argparse
import gzip
import hashlib
import itertools
import json
from pathlib import Path
import subprocess
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
D1 = HERE.parent / '2027-01-02-h8-d1'
DRIVER = ROOT / 'agent/tool/h8_creation.py'


def check(ok, name):
    if not ok:
        raise ValueError(name)


def read(path):
    return json.loads(path.read_bytes())


def lines(data):
    return [json.loads(row) for row in data.splitlines()]


def wire(x):
    return json.dumps(x, ensure_ascii=False, separators=(',', ':'))


def units(x):
    return len(wire(x).encode('utf-16-le')) // 2


def material(frame):
    # Compare all author/evidence messages. Only the policy label and the
    # three retired counters can differ here. Cost includes the whole frame.
    result = []
    for msg in frame['input'][1:]:
        content = msg['content']
        data = json.loads(content if isinstance(content, str) else content[0]['text'])
        if 'task' in data:
            del data['task']['policy']
        if 'remaining' in data:
            old = data.pop('remaining')
            data['progress'] = {k: v for k, v in old.items()
                                if k not in ('decisions', 'time', 'tools')}
        result.append((msg['role'], data))
    return result


def compare(case):
    old = read(D1 / 'metrics.json')['common']
    with gzip.open(D1 / 'first.jsonl.gz', 'rb') as stream:
        originals = [json.loads(next(stream)) for _ in range(3)]
    short = case['short']
    check([r['task'] for r in short] == ['answer', 'cite', 'question'], 'common tasks')
    check(len({wire(r['wires'][0]) for r in short}) == 1, 'different initial packet')
    table = {}
    for i, row in enumerate(short, 1):
        name = f'D01-{i:02}'
        frames = row['wires']
        prior = originals[i - 1]
        check(prior['id'] == name and sum(map(units, prior['wires'])) == old[name]['d1']['inner']
              and list(map(material, frames)) == list(map(material, prior['wires'])), 'same task')
        total = sum(map(units, frames))
        for f in frames:
            check(units(f) <= 16384 and '"remaining"' not in wire(f), 'wire')
        check(total == row['units'], 'input measurement')
        for base in old[name].values():
            check(base['callbacks'] == len(frames) and base['phase'] == row['phase'], name)
        table[name] = {k: v['inner'] for k, v in old[name].items()} | {'s1': total}
    paths = case['paths']
    check(len({x['first'] for x in paths}) == 1 and len(paths) == 4, 'initial packet')
    check([(r['path'], r['phase']) for r in paths] == [
        (['search'] + middle + [end], phase)
        for middle in ([], ['spawn', 'report', 'wait'])
        for end, phase in [('answer', 'answered'), ('ask', 'waiting')]], 'choices')
    return table


def privacy(cases):
    prior = lines((HERE / 'before/literal.log').read_bytes())
    rows = cases['literal']['rows']
    keys = list(itertools.product(('text', 'parent', 'author'), (False, True),
                                  ('question', 'stop', 'control')))
    for batch in (prior, rows):
        check(sorted((r['source'], r['restart'], r['field']) for r in batch) == sorted(keys),
              'handoff combinations')
    check(all(r['reason'] == ('received' if r['field'] == 'control' else 'privateMaterial')
              for r in rows), 'handoff authorization')
    check(len({r['wire'] for r in rows if r['field'] == 'control'}) == 1, 'scoped input')
    previous = lines((HERE / 'before/second.log').read_bytes())
    check([r['request']['target'] for r in previous] == [1, 2, 3] and
          len({r['wire'] for r in previous}) == 3, 'D1 exposure')
    blind = cases['blind']['rows']
    check([(r['changed'], r['target']) for r in blind] ==
          list(itertools.product((False, True), (1, 2, 3))), 'blind controls')
    for row in blind:
        text = '小禾正要开口说' if row['changed'] else '林舟正要开口说'
        task = json.loads(row['wire']['input'][1]['content'])['task']
        check(task['selection'] == {'text': text} and task['tools'] == [] and
              set(task) == {'canEdit', 'goal', 'policy', 'scope', 'selection', 'tools', 'until'},
              'blind disclosure')
    check(len({wire(r['wire']).replace('小禾正要开口说', '林舟正要开口说') for r in blind}) == 1,
          'blind differential')
    check([cases['scope'][k]['reason'] for k in ('memory', 'cut', 'folded')] ==
          ['privateMaterial', 'evidenceGap', 'privateMaterial'], 'scope')


def totals(row):
    for key, n in [('task', 2), ('work', 3)]:
        usage = row[key]
        check(usage['attempts'] == n and usage['unknownResults'] == usage['unavailable'] == 0,
              'attempts')
        for field, receipt, estimate in [
                ('inputTokens', 11, None), ('outputTokens', None, 4),
                ('cacheReadTokens', 0, None), ('cacheWriteTokens', None, 5),
                ('usdMicros', 51, 17)]:
            check(usage[field] == dict(receipt=receipt, estimate=estimate,
                                       unknown=n - (receipt is not None) - (estimate is not None)),
                  field)


def interruptions(rows):
    expected = [
        ('journal/prepare', 0, 'unsent', 'answered'),
        ('journal/sent', 0, 'unknown', 'unknown'),
        ('event/settle', 1, 'unknown', 'unknown'),
        ('journal/settle', 1, 'answered', 'answered'),
        ('settle', 1, 'answered', 'answered'),
        ('journal/reply', 0, 'ready', 'answered'),
        ('journal/received', 1, 'received', 'answered')]
    check([(r['hook'], r['calls'], r['outcome'], r['after']) for r in rows] == expected
          and all(r['exit'] == -9 and r['automatic'] == 0 for r in rows), 'interruptions')


def evaluate(main, review):
    plan = read(HERE / 'cases.json')
    order = list(plan['cases'])
    check(plan['rounds'] == 3 and len(order) == 24 and len(main) == 72, 'main count')
    check([(r['round'], r['id']) for r in main] == list(itertools.product(range(1, 4), order)),
          'missing or duplicated cases')
    batch = [{k: v for k, v in row.items() if k != 'round'} for row in main]
    check(batch == batch[:24] * 3, 'unstable')
    check([r['id'] for r in review] == list(read(HERE / 'review.json')) and len(review) == 8,
          'review cases')
    c = {r['id']: r for r in [*batch[:24], *review]}
    for name, n in [('long', 22), ('independent', 112)]:
        row = c[name]
        check(row['calls'] == n + 1 and row['tools'] == n and row['ranges'] and
              0 < row['units'] - row['beforeRestart'] <= row['peak'] <= 16384, 'session')
    check(c['independent']['beforeRestart'] > 1000000, 'long session')
    g = c['goal']
    check(g['calls'] == 109 and g['units'] > 1000000 and g['output'] > 200000 and
          g['oldSimulatedFee'] == g['units'] + 4*g['output'], 'goal')
    check(c['jobs']['jobs'] == {f'r{i}': 'consumed' for i in range(1, 10)} and
          c['jobs']['calls'] == 28 and c['child']['childCalls'] == 9, 'readers')
    for name, expected in {
        'parallel': dict(parallel='checkpoint_busy', fifth='concurrencyLimit'),
        'route': dict(reason='route'), 'outstanding': dict(reason='outstanding'),
        'uses': dict(reason='invalidReport'), 'double': dict(reason='unavailableReport'),
        'repeat': dict(before='paused', after='answered', calls=3),
        'window': dict(reason='inputLimit', calls=0),
        'output': dict(reason='outputLimit', phase='failed'),
        'time': dict(phase='done', valid=True, activeMs=200000, days=3, calls=5),
        'unknown': dict(unresolved='unknown', independent='answered', calls=2),
        'identity': dict(calls=2, phase='answered', replayed=True),
        'progress': dict(newEvidence='ready', sameEvidence='paused', calls=4),
        'method': dict(reason='draft_conflict', calls=3),
        'cancel': dict(jobs=dict(r1='cancelled', r2='consumed'), calls=5),
        'reminder': dict(phase='cancelled', calls=1), 'reselect': dict(round=2, calls=5),
        'decoder': dict(actions=['delegate_spawn', 'report', 'delegate_wait', 'answer'],
                        phase='answered'),
    }.items():
        check(c[name] == dict(id=name, **expected), name)
    check(c['timeout']['rows'] == [
        dict(elapsed=n, phase='answered' if n < 60000 else 'unknown', fee=13)
        for n in (59999, 60000, 60001)], 'timeout')
    check(c['interleave']['rows'] == [
        dict(operation=op, fee=31, old='unknown', calls=2 if op == 'correct' else 1)
        for op in ['stop', 'revoke', 'correct']], 'late results')
    totals(c['usage'])
    alert = c['alerts']['alerts']
    check(alert['ask'] and alert['threshold'] == alert['usdMicros']['receipt'] == 100 and
          alert['period'] == '2027-01-02' and c['alerts']['calls'] == 4 and
          c['alerts']['stopped'] == 'stop', 'alerts')
    author = c['author']['rows']
    check([r['op'] for r in author] == ['stop', 'revoke', 'reject', 'accept', 'correct']
          and [r['after'] - r['before'] for r in author] == [0, 0, 1, 2, 0]
          and all(r['restored'] == 101 for r in author)
          and author[2]['body'] == '潮声里林舟正要开口说。灯火未灭。'
          and author[3]['body'] == '潮声里林舟只听船夫提过陈默的名字。灯火未灭。'
          and author[3]['covered'] == 100, 'author')
    privacy(c)
    interruptions(c['cuts']['rows'])
    return compare(c['autonomy'])


def archive():
    return gzip.decompress((HERE / 'results.jsonl.gz').read_bytes()), (HERE / 'review.jsonl').read_bytes()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--rerun', action='store_true', help='also rerun all synthetic probes')
    args = parser.parse_args()
    for entry in (HERE / 'SHA256SUMS').read_text().splitlines():
        checksum, name = entry.split('  ', 1)
        check(hashlib.sha256((ROOT / name).read_bytes()).hexdigest() == checksum, name)
    baseline = read(HERE / 'baseline.json')
    hosts = read(D1 / 'hosts.json')
    check(len(baseline) == 21 and len(hosts) == 16 and
          all(baseline[k] == v[1] for k, v in hosts.items()), 'D1 baseline')
    raw, extra = archive()
    table = evaluate(lines(raw), lines(extra))
    check(table == read(HERE / 'metrics.json'), 'common metrics')
    if args.rerun:
        for mode, expected in [('run', raw), ('review', extra)]:
            check(subprocess.check_output([sys.executable, '-B', DRIVER, mode], cwd=ROOT,
                                          stdin=subprocess.DEVNULL) == expected, mode)
    print('PASS S1 24 x 3, 21 kills included, 8 additional cases')
    print(json.dumps(table, sort_keys=True))


if __name__ == '__main__':
    main()
