"""Read only the R2 observations and the original frozen evidence. No Dart or DB."""
import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path
import runpy
import sys

import cancelcheck
import historycheck
import reviewcheck
import timecheck

if not __debug__:
    raise RuntimeError('Enable assertions for evidence verification')

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
PRIOR = HERE.parent / '2027-01-01-h8-r1'
CHECKS = dict(time=timecheck, cancel=cancelcheck, history=historycheck)


def sha(p):
    return hashlib.sha256(p.read_bytes()).hexdigest()


assert sha(HERE / 'cases.json') == '1159e91c38a3a406f49e7121c6a7227836576b515d2817f8c4f8e2ee54845073'
PLAN = json.loads((HERE / 'cases.json').read_bytes())
assert sha(PRIOR / 'SHA256SUMS') == PLAN['r1']
for line in (PRIOR / 'SHA256SUMS').read_text().splitlines():
    expected, file = line.split(maxsplit=1)
    assert sha(ROOT / file) == expected, file


def unique(pairs):
    record = dict(pairs)
    assert len(record) == len(pairs)
    return record


def read(path):
    return [json.loads(line, object_pairs_hook=unique) for line in path.read_bytes().splitlines()]


def arm(folder, name):
    return {key: read(folder / f'{name}-{key}.jsonl') for key in CHECKS}


def check(groups, fixed):
    assert set(groups) == set(CHECKS)
    cases = [case for k in CHECKS for case in PLAN[k]]
    if fixed:
        cases += list(PLAN['afterOnly'])
    expected = Counter((key, sample) for key in cases for sample in range(PLAN['rounds']))
    rows = [r for g in groups.values() for r in g]
    assert Counter((r['id'], r['sample']) for r in rows) == expected
    assert len(rows) == PLAN['after' if fixed else 'before']
    metrics = {key: reducer.verify(groups[key], fixed) for key, reducer in CHECKS.items()}
    # Identify only the original audit failures. Expanded cases are measured separately.
    failures = Counter()
    for row in rows:
        case = row['id']
        assert all(cut['exit'] == -9 for cut in row.get('cuts', []))
        if case not in PLAN['originalFailures']:
            continue
        if case.startswith('T'):
            failed = any(e['activeMs'] >= PLAN['limits']['activeMs'] for e in row['entries'])
        elif case.startswith('C'):
            failed = row[{'C03':'step', 'C04':'answer', 'C05':'start'}[case]] != 'request_conflict'
        elif case == 'D01':
            failed = (row['step'], row['again'], row['correct']) != ('waiting', 'waiting', 'correct')
        else:
            failed = 'blocked' in row['replay']
        if failed:
            failures[case] += 1
    assert failures == Counter([] if fixed else PLAN['originalFailures'] * PLAN['rounds'])
    kills = sum(len(r.get('cuts', [])) for r in rows)
    assert kills == (135 if fixed else 111)
    return dict(rows=len(rows), kills=kills, originalFailures=sum(failures.values()), **metrics)


def probes(folder):
    for name in ('before', 'after'):
        print(name, json.dumps(check(arm(folder, name), name == 'after'), sort_keys=True))
    print('PASS 44 common branches x 3 per arm + 4 new boundaries x 3 = 276 executions')
    reviewcheck.verify(folder / 'review', read)


def regression(folder, detail):
    # R1 fixtures exercise the new host. Before files remain in their original archive.
    sys.path.insert(0, str(PRIOR))
    try:
        r1 = runpy.run_path(str(PRIOR / 'verify.py'))
        r1['probes'](PRIOR, detail)
        names = ['clocks', 'answers', 'reserves', 'sibling', 'history', 'edges']
        for name in names:
            p = 'after-' + name + '.jsonl'
            assert (folder / 'r1' / p).read_bytes() == (PRIOR / p).read_bytes(), p
        print('PASS R2 matches 99 R1 records and seven cross-checks byte for byte')
        r1['regression'](folder / 'regression', detail)
    finally:
        sys.path.pop(0)


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--data', type=Path, default=HERE)
    parser.add_argument('--detail', action='store_true')
    parser.add_argument('--probes-only', action='store_true')
    args = parser.parse_args()
    probes(args.data)
    if not args.probes_only:
        regression(args.data, args.detail)
