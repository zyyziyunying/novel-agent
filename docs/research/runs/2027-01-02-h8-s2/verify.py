"""Recompute S2 from the raw rows, or reproduce them on fresh synthetic sites."""
import argparse
from collections import Counter
import gzip
import hashlib
import itertools
import json
from pathlib import Path
from statistics import median
import subprocess
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
S1 = HERE.parent / '2027-01-02-h8-s1'
DRIVER = ROOT / 'agent/tool/h8_resume.py'


def check(value, label):
    if not value:
        raise ValueError(label)


def read(path):
    return json.loads(path.read_bytes())


def rows(data):
    return [json.loads(line) for line in data.splitlines()]


def interruptions(group, author):
    phases = {
        'resume': ('ready', 'ready'), 'prepare': ('ready', 'prepared'),
        'sent': ('prepared', 'unknown'), 'selected': ('unknown', 'local'),
        'read': ('local', 'ready'), 'received': ('unknown', 'ready'),
        'reply': ('waiting', 'ready'), 'cancelChild': ('ready', 'ready'),
        'stop': ('ready', 'ready'), 'draft': ('unknown', 'done'),
    }
    expected = []
    for op in (['register', 'accept', 'reject'] if author else phases):
        for i, edge in enumerate(['before', 'after']):
            row = dict(op=op, edge=edge, exit=-9,
                       callbacks=int(op in ('selected', 'read', 'received', 'draft')))
            if author:
                row.update(priorReceipt=bool(i), commits=1, versions=1 + (op == 'accept'),
                           coverage=101 - (op == 'accept'))
            else:
                row.update(phase=phases[op][i], automatic=0, resumedCalls=0)
            expected.append(row)
    check(group == expected, 'transaction boundary')


def validate(main, extra):
    plan = read(HERE / 'cases.json')
    order = list(plan['groups'])
    check(len(order) == 16 and plan['rounds'] == 3 and len(main) == 48, 'matrix')
    check([(r['round'], r['id']) for r in main] == list(itertools.product(range(1, 4), order)),
          'missing round or case')
    batch = [{k: v for k, v in r.items() if k != 'round'} for r in main]
    check(batch == batch[:16] * 3, 'unstable')
    check([r['id'] for r in extra] == list(read(HERE / 'supplement.json')) and len(extra) == 7,
          'supplement')
    c = {r['id']: r for r in [*batch[:16], *extra]}
    for case, expected in {
        'owner': dict(active=['checkpoint_busy'] * 3, released=['opened'] * 2,
                      backup='archived', calls=1),
        'pages': dict(during='running', after='answered', calls=1),
        'epochs': dict(late='blocked', jobs=dict(r1='cancelled'), after='answered'),
        'fresh': dict(old='blocked', sibling='valid', new='accepted', selectionRound=2),
        'knowledge': dict(memory='draft_conflict', history='draft_conflict', truncated=True),
        'reports': dict(received='draft_conflict', consumed='draft_conflict'),
        'unknown': dict(old='unknown', new='answered', calls=2, unknown=1),
        'waiting': dict(pending='waiting', after='answered', calls=2, days=5),
        'late': dict(attempts=2, phase='answered', old='archived'),
        'targets': dict(drafts=0, changed=[100]),
        'deadline': dict(phase='unknown', fee=8, revoked=True),
        'clients': dict(during='running', other='checkpoint_busy', after='answered', calls=1),
        'failed': dict(failed='confirmedFailure', attempts=3, after='answered'),
        'roundTrip': dict(old='draft_conflict', independent='answered'),
        'missing': dict(missing='gap', damaged='blocked', other='answered'),
    }.items():
        check(c[case] == dict(id=case, **expected), case)
    check(c['scans']['rows'] == [
        dict(kind=k, stage=s, read=k != 'unvisited', accepted=k == 'unvisited')
        for k in ('hit', 'miss', 'unvisited') for s in ('draft', 'register', 'accept')], 'scan')
    check(c['lifecycle']['rows'] == [
        dict(chapter=n, search=search, observed=observe,
             valid=n == 99 and not search, accepted=n == 99 and not search)
        for n in (100, 99) for search in (True, False) for observe in (True, False)], 'retirement')
    check(c['fold']['ranges'] and all(1 < start <= end < 22 for start, end in c['fold']['ranges'])
          and c['fold']['restore'] == 'draft_conflict', 'folds')
    check(c['siblings']['rows'] == [
        dict(retry=r, jobs=dict(r1='consumed', r2='consumed' if r else 'cancelled'),
             calls=8 if r else 6) for r in (True, False)], 'independent reports')
    check(c['integrity']['rows'] == [dict(loss=loss, commits=int(loss == 'trace'))
          for loss in ('trace', 'current', 'receipt', 'call')], 'required evidence')
    check(c['scale']['rows'] == [dict(prior=n, traceRemoved=n * 4, progressReads=1,
                                     automatic=0, calls=n+1) for n in (2, 40)], 'recovery')
    for group in ['cuts', 'authorCuts']:
        interruptions(c[group]['rows'], group == 'authorCuts')
    totals = Counter()
    for row in main:
        case = row['id']
        if case in ('scans', 'lifecycle'):
            for r in row['rows']:
                totals[case + ('Allowed' if r['accepted'] else 'Blocked')] += 1
        if case in ('cuts', 'authorCuts'):
            totals['kills'] += len(row['rows'])
    return dict(totals)


def measures(records):
    check([(r['format'], r['round'], r['turns']) for r in records] ==
          list(itertools.product([10, 11], range(1, 4), [2, 40, 112])), 'measurements')
    table = {}
    for version, count in itertools.product([10, 11], [2, 40, 112]):
        batch = [r for r in records if r['format'] == version and r['turns'] == count]
        for r in batch:
            first = version == 10
            check(r['calls'] == count + 1 and r['workCommits'] == 4*count and
                  r['journalCommits'] == (3*count if first else 0) and
                  r['journalRows'] == (3*count+1 if first else 0) and
                  r['verifiedFrames'] == (count if first else 0) and
                  r['progressRows'] == (None if first else 1) and
                  (r['progressBytes'] is None if first else r['progressBytes'] > 0) and
                  r['totalUs'] >= r['restoreUs'] > 0 and r['nextUs'] > 0, 'measurement')
        table[f'{version}/{count}'] = {
            'commits': batch[0]['workCommits'] + batch[0]['journalCommits'],
            'progressBytes': batch[0]['progressBytes'],
            'verifiedFrames': batch[0]['verifiedFrames'],
            'restoreUs': median(r['restoreUs'] for r in batch),
            'totalUs': median(r['totalUs'] for r in batch),
            'throughNextUs': median(r['totalUs']+r['nextUs'] for r in batch)}
    return table


def footprint():
    sys.path.insert(0, str(DRIVER.parent))
    import h8_resume as host
    def source(directory):
        return {p.relative_to(directory).with_suffix(''): p for p in directory.rglob('*.dart.in')}
    base, new = source(host.COMMON), source(host.SOURCE)
    selected = {k: v for k, v in (base | new).items() if k.name not in host.RETIRED}
    def count(files):
        return sum(len(p.read_bytes().splitlines()) for p in files.values())
    return {'s1': count(base), 's2': count(selected), 'newFiles': len(new),
            'shared': len(selected) - len(new), 'retired': len(host.RETIRED)}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--rerun', action='store_true')
    parser.add_argument('--detail', action='store_true')
    args = parser.parse_args()
    for manifest in [S1, HERE]:
        for line in (manifest / 'SHA256SUMS').read_text().splitlines():
            sha, path = line.split('  ', 1)
            check(hashlib.sha256((ROOT / path).read_bytes()).hexdigest() == sha, path)
    expected = {'run': (HERE / 'results.jsonl').read_bytes(),
                'supplement': (HERE / 'supplement.jsonl').read_bytes(),
                's1': gzip.decompress((S1 / 'results.jsonl.gz').read_bytes()),
                'review': (S1 / 'review.jsonl').read_bytes()}
    totals = validate(rows(expected['run']), rows(expected['supplement']))
    table = measures(rows((HERE / 'measure.jsonl').read_bytes()))
    metrics = dict(matrix=totals, measurements=table, lines=footprint())
    check(metrics == read(HERE / 'metrics.json'), 'summary')
    if args.rerun:
        for mode, sample in expected.items():
            check(subprocess.check_output([sys.executable, '-B', DRIVER, mode], cwd=ROOT,
                                          stdin=subprocess.DEVNULL) == sample, mode)
    print('PASS S2 16 x 3, 78 kills included, 7 additional cases, 18 measurements')
    if args.detail:
        print(json.dumps(metrics, sort_keys=True))


if __name__ == '__main__':
    main()
