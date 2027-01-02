"""Offline acceptance for the four-file R5 change on the frozen S3 host."""
from hashlib import sha256
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
sys.path[:0] = [str(ROOT / 'agent/tool'), str(HERE.parent / '2027-01-02-h8-s3')]
import h8r5 as driver
import verify as s3

check, records = s3.check, s3.records
MODES = ('extra', 'r5', *driver.s3.BATCHES, 'paired')


def cases(extra, more):
    """Derive just the five changed observations from the eleven original controls."""
    before = records((HERE / 'before.jsonl').read_bytes())
    check(len(before) == 11 and '1811' in before[0]['result'] and
          before[0]['before']['node'] != before[0]['reopened']['node'] and
          before[0]['reopened']['blocked'] == 'draft_conflict', 'original collision')
    check(all(before[i]['replay'] == 'checkpoint_busy' and not before[i]['receipt']
              for i in (4, 6)), 'original cancellation')
    check(before[8]['during'] is False and before[8]['acceptDuring'] == 'draft_conflict'
          and all(before[i]['acceptAfter'] == 'ok' for i in (8, 9)), 'original dispute')
    expected = before.copy()
    first = before[0]['before']
    expected[0] = dict(before[0], result='request_conflict', extracted=[], after=first,
                       reopened=dict(first, owner=False))
    expected[4] = dict(before[3], cancelFirst=True)
    expected[6] = dict(before[5], cancelFirst=True, status='cancelled')
    expected[8] = dict(before[8], changed=[99], after=False, acceptAfter='draft_conflict')
    expected[9] = dict(before[9], after=False, acceptAfter='draft_conflict')
    check(extra == expected * 3, 'repair or control changed')

    conflict = 'request_conflict'
    issues = [dict(op=op, id=key, code=conflict, writes=0)
              for op in ('rebuildMemory', 'reextractMemory') for key in ('g', 'read')]
    reverse = dict(codes=[conflict, conflict, conflict, 'model_failed'], first=[1, 2, 2],
                   calls=102, covered=101, replay=True)
    branches = dict.fromkeys(['draft', 'register', 'add', 'retry'], 'draft_conflict')
    history = [dict(branches, mode='branches', accepted='fresh'),
               dict(mode='unselected', accepted='g'), dict(mode='transfer', reader=[100])]
    cancels = []
    for stage, status, sent in [('prepare', 'unsent', 2), ('selected', 'cancelled', 4),
                                ('lost', 'unknown', 3), ('late', 'unknown', 3), ('received', 'settle', 3)]:
        for edge in (['before', 'after'] if stage in ('prepare', 'selected') else ['live']):
            cuts = [] if edge == 'live' else [
                dict(op=stage, edge='after', callbacks=int(stage == 'selected'), exit=-9),
                dict(op='cancelChild', edge=edge, callbacks=0, exit=-9)]
            cancels.append(dict(stage=stage, edge=edge, cuts=cuts, status=status, sent=sent,
                                cancelled=stage == 'selected',
                                unknown=int(status == 'unknown'), receipt=status != 'unknown', phase='answered'))
    check(more == [dict(collisions=issues, reverse=reverse), dict(rows=history),
                   dict(rows=cancels)] * 3, 'supplement changed')


def assembly(build):
    check(build['inputs'] == driver.inputs(), 'R5 source drift')
    check(build['before']['observations'] == driver.checksum(HERE / 'before.jsonl'), 'original output')
    kernels = {build[k]['kernel'] for k in ('candidate', 'before', 'baseline')}
    check(len(kernels) == 3 and all(re.fullmatch('[0-9a-f]{64}', k) for k in kernels),
          'control kernel mixed into candidate')
    base = json.loads((driver.s3.DATA / 'build.json').read_bytes())
    check(build['baseline']['assembled'] == base['baseline']['assembled'], 'S1 baseline')
    with tempfile.TemporaryDirectory(dir=driver.LOCAL, prefix='r5-check-') as tmp:
        top = Path(tmp)
        for key in ('before', 'candidate'):
            work = top / key
            driver.prepare(work, before=key == 'before')
            check(driver.files(work) == build[key]['assembled'], key + ' files')
        old, new = (build[k]['assembled'] for k in ('before', 'candidate'))
        check(old.keys() == new.keys() and {k for k in old if old[k] != new[k]} == driver.CHANGED,
              'test or runtime drift')
        sizes = {k: [len((top / arm / k).read_bytes().splitlines())
                     for arm in ('before', 'candidate')] for k in sorted(driver.CHANGED)}
        delta = sum(b - a for a, b in sizes.values())
        baseline = json.loads((driver.s3.DATA / 'metrics.json').read_bytes())['footprint']['candidate']
        return dict(files=sizes, before=baseline, delta=delta, after=baseline + delta)


def verify(folder):
    build = json.loads((folder / 'build.json').read_bytes())
    size = assembly(build)
    check(set(build['batches']) == set(MODES), 'missing batch')
    rows = {}
    for name in MODES:
        prior = name in driver.s3.BATCHES
        raw = (s3.read(name) if folder == HERE and prior else
               (folder / (name + '.jsonl')).read_bytes())
        if prior:
            check(raw == s3.read(name), 'S3 regression: ' + name)
        rows[name] = records(raw)
        expected = dict(kernel=build['candidate']['kernel'], sha256=sha256(raw).hexdigest(), rows=len(rows[name]))
        if name == 'paired':
            expected['baseline'] = build['baseline']['kernel']
        check(build['batches'][name] == expected, 'output identity: ' + name)
    cases(rows['extra'], rows['r5'])
    timed = s3.paired_checks.validate(rows['paired'])
    check(timed['passed'], 'recovery threshold')
    return dict(footprint=size, cross=s3.cross(rows['cross']), story=s3.story(rows['story']),
                paired=timed)


def main(args):
    if args not in ([], ['--rerun']):
        raise SystemExit('offline only: [--rerun]')
    for line in (HERE / 'SHA256SUMS').read_text().splitlines():
        expected, path = line.split('  ', 1)
        check(driver.checksum(ROOT / path) == expected, path)
    subprocess.run([sys.executable, '-B', driver.s3.DATA / 'verify.py'], cwd=ROOT, check=True)
    archived = verify(HERE)
    check(archived == json.loads((HERE / 'metrics.json').read_bytes()), 'metrics')
    if args:
        name = subprocess.check_output([sys.executable, '-B', ROOT / 'agent/tool/h8r5.py', 'run'],
                                       cwd=ROOT, stdin=subprocess.DEVNULL, text=True).strip()
        check(re.fullmatch(r'\.local/h8r5-run-[a-z0-9_]+', name), 'temporary output')
        fresh = verify(ROOT / name)
        print(name, fresh['paired']['workloads']['112']['savingsPct'])
    print('PASS R5: 11 review cases and 3 supplemental groups x 3, S3 regressions, 18 pairs')


if __name__ == '__main__':
    main(sys.argv[1:])
