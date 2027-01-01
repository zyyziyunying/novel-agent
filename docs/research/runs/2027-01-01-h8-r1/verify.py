"""Read-only R1 evidence checks. No Dart process, work database or transport."""
import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path
import runpy
import sys

import answers
import audit
import clocks
import reserves

if not __debug__:
    raise RuntimeError('Assertions must be enabled')

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
H85 = HERE.parent / '2026-12-31-h85'
GROUPS = dict(clocks=clocks, answers=answers, reserves=reserves)


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


assert sha(HERE / 'cases.json') == '11a855a4942007b93cf80f0c978a49abe3e9ecda4797bf2d220267885af236ec'
PLAN = json.loads((HERE / 'cases.json').read_bytes())
assert sha(H85 / 'SHA256SUMS') == PLAN['frozenH85']
for line in (H85 / 'SHA256SUMS').read_text().splitlines():
    digest, file = line.split(maxsplit=1)
    assert sha(ROOT / file) == digest, file


def unique(items):
    result = dict(items)
    assert len(result) == len(items), 'duplicate JSON key'
    return result


def read(folder, arm, group):
    rows = (folder / f'{arm}-{group}.jsonl').read_text(encoding='utf-8').splitlines()
    return [json.loads(line, object_pairs_hook=unique) for line in rows]


def same(rows, expected):
    def encode(value):
        return json.dumps(value, sort_keys=True, allow_nan=False)
    assert encode(rows) == encode(expected), (rows, expected)


def sibling(rows, fixed):
    # Both branches belong to the same goal. A committed reply on the
    # sibling establishes a later lower bound than the work clock cursor.
    def totals(active):
        return dict(activeMs=active, waitMs=179999, paid=3308, reserved=0,
                    unknownCost=0, requests=1, feeLeft=245760 - 3308)

    same(rows, [dict(cut='journal/reply', method='exception', cursor=5, linked=4,
                     replyAt=180999, before=totals(179999), auditAt=1001,
                     audit=totals(179999 if fixed else 1), control='cancel',
                     stop=-1 if fixed else 1001, floor=1000, afterAt=181000,
                     after=totals(180001 if fixed else 2), recover='expired' if fixed else 'ready',
                     step=None if fixed else 'waiting', calls=1 if fixed else 2, automatic=0, revision=0)])


def matrix(data, fixed, detail=False):
    assert data.keys() == GROUPS.keys()
    arm = PLAN['arms'][int(fixed)]
    ids, failures = [], []
    kills = audited = audit_kills = 0
    for group, reducer in GROUPS.items():
        rows = data[group]
        expected = Counter((case, sample) for case in PLAN[group] for sample in range(PLAN['samples']))
        assert Counter((r['id'], r['sample']) for r in rows) == expected, group
        metrics = reducer.verify(rows, fixed)
        if detail:
            print(arm, group, json.dumps(metrics, sort_keys=True))
        for row in rows:
            case = row['id']
            ids.append(case)
            cuts = row.get('cuts', [])
            assert all(c['exit'] == -9 for c in cuts), case
            kills += len(cuts)
            if int(case[1:]) > PLAN['auditPrefixes'][case[0]]:
                continue
            audited += 1
            audit_kills += len(cuts)
            if ((case.startswith('C') and row['calls'] > 0)
                    or ('branch' in row and row['branch']['occurrences'] != 1)
                    or (case.startswith('A') and row.get('reuse') == 'start')
                    or (case == 'R03' and row['step'] == 'checkpoint_busy')):
                failures.append(case)
    assert (len(set(ids)), len(ids), kills, audited, audit_kills) == (33, 99, 78, 63, 45)
    assert Counter(failures) == Counter([] if fixed else PLAN['auditFailures'] * 3), failures
    return dict(rows=len(ids), kills=kills, auditRows=audited, auditKills=audit_kills,
                failedAuditRows=len(failures), failedAuditBranches=list(dict.fromkeys(failures)))


def probes(folder, detail=False):
    import history
    import edges
    for fixed, arm in enumerate(PLAN['arms']):
        data = {group: read(folder, arm, group) for group in GROUPS}
        print(arm, matrix(data, bool(fixed), detail))
        if not fixed:
            audit.verify(PLAN, data, lambda a, g: read(HERE, a, g), same)
        sibling(read(folder, arm, 'sibling'), bool(fixed))
        history.verify(read(folder, arm, 'history'), bool(fixed))
        edges.verify(read(folder, arm, 'edges'), bool(fixed))
    print('PASS C01-C09 A01-A14 R01-R10, 99 per arm, 7 additional cross-checks per arm')


def regression(folder, detail=False):
    # Use exactly the old reducers and thresholds on the newly generated arm.
    assert sum(len(p.read_bytes().splitlines()) for p in folder.glob('*.jsonl')) == PLAN['regression']['h85']
    sys.path.insert(0, str(H85))
    try:
        runpy.run_path(str(H85 / 'verify.py'))['verify'](folder, quick=False, detail=detail)
    finally:
        sys.path.pop(0)


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--data', type=Path, default=HERE)
    parser.add_argument('--detail', action='store_true')
    parser.add_argument('--probes-only', action='store_true')
    args = parser.parse_args()
    probes(args.data, args.detail)
    if not args.probes_only:
        regression(args.data / 'regression', args.detail)
