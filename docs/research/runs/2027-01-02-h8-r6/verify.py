"""Verify the R6 offline record against the accepted R5 evidence."""
from hashlib import sha256
import json
from pathlib import Path
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
sys.path.insert(0, str(ROOT / 'agent/tool'))
import h8r6 as driver
sys.path.insert(0, str(driver.prior.s3.DATA))
import paired_checks


def check(value, message):
    if not value:
        raise ValueError(message)


def scenarios():
    writes = []
    for memory, change, calls in [('rebuildMemory', 'saveChapter', 101),
                                   ('reextractMemory', 'restoreVersion', 1)]:
        for order in ['editFirst', 'memoryFirst']:
            writes.append(dict(order=order, winner=memory, calls=calls, coverage=101))
        writes.append(dict(order='serial', winner=change, calls=0, coverage=0 if calls == 101 else 101))
    ended = []
    for op in ['stop', 'retry', 'reselect', 'revoke']:
        sent = op != 'stop'
        row = dict(op=op, phase='terminated', lookup='terminated', calls=5 if sent else 4)
        if op == 'revoke':
            row['lookup'] = 'unknown'
        else:
            row['cut'] = dict(op='selected' if sent else 'prepare', edge='after',
                              callbacks=int(sent), exit=-9)
        ended.append(row)
    return dict(writes=writes, conflicts=['createChapter', 'verifyDependencies'], rows=ended)


def verify():
    for line in (HERE / 'SHA256SUMS').read_text().splitlines():
        expected, path = line.split('  ', 1)
        check(driver.checksum(ROOT / path) == expected, path)
    subprocess.run([sys.executable, '-B', driver.prior.DATA / 'verify.py'], cwd=ROOT, check=True)
    build = json.loads((HERE / 'build.json').read_bytes())
    before = json.loads((driver.prior.DATA / 'build.json').read_bytes())['batches']
    with tempfile.TemporaryDirectory(dir=driver.LOCAL, prefix='r6-check-') as tmp:
        work = Path(tmp)
        driver.prepare(work)
        check(driver.sources(work) == build['sources'], 'assembly')
    check(set(build['batches']) == set(driver.BATCHES), 'missing batch')
    for name in driver.BATCHES:
        if name in ('r6', 'run', 'review'):
            raw = (HERE / (name + '.jsonl')).read_bytes()
        else:
            raw = driver.reference(name)
        rows = [json.loads(line) for line in raw.splitlines()]
        digest = sha256(raw).hexdigest()
        check(build['batches'][name] == dict(kernel=build['kernel'], rows=len(rows), sha256=digest), name)
        if name == 'r6':
            check(rows == [scenarios()] * 3, 'author and session outcomes')
        elif name in ('run', 'review'):
            # Undo only the three intended differences, then compare every field.
            for item in rows:
                for row in item.get('rows', []):
                    if item['id'] == 'scale' and row['traceRemoved'] == 0:
                        row['traceRemoved'] = 4 * row['prior']
                    if item['id'] == 'interleave' and row['old'] == 'terminated':
                        row['old'] = 'unknown'
                    if item['id'] == 'cuts' and row['op'] == 'stop' and row['edge'] == 'after':
                        check(row['phase'] == 'terminated', 'committed stop')
                        row['phase'] = 'ready'
            old = driver.prior.s3.reference(name)
            check(raw == driver.reference(name) and rows == [json.loads(r) for r in old.splitlines()], name)
        else:
            check(digest == before[name]['sha256'], 'R5 regression: ' + name)
    pairs = [json.loads(r) for r in (HERE / 'paired.jsonl').read_bytes().splitlines()]
    check(paired_checks.validate(pairs)['passed'], 'separate recovery comparison')
    print('PASS R6: 12 cases x 3, nine batches on one candidate, 18 separate pairs')


if __name__ == '__main__':
    if sys.argv[1:]:
        raise SystemExit('offline verification takes no arguments')
    verify()
