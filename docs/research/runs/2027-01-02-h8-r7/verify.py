"""Verify the three R7 outcomes, runtime changes and unchanged R6 observations."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
sys.path.insert(0, str(ROOT / 'agent/tool'))
import h8r7 as driver


def check(ok, message):
    if not ok:
        raise ValueError(message)


def expected():
    def memory(count, last, changed):
        return dict(reads=16, from99=count, last=last, hit=100,
                    phase='done', changed=changed, register='draft_conflict')

    usage = []
    for control in ['none', 'stop', 'revoke', 'correct', 'cancelChild']:
        active = control in ('none', 'cancelChild')
        usage.append(dict(control=control, phase='ready' if active else 'terminated',
                          status='failed' if control == 'none' else 'unknown',
                          usdMicros=31, inputTokens=66, gate='cost_confirmation', extra=0))
    no_change = dict(reason='unchanged', fee=9, next='done')
    return [dict(memory=dict(open=memory(0, 84, 85), resolved=memory(2, 86, 99))),
            dict(rows=usage), dict(live=no_change, restart=no_change, controls=['invalid', 'unknown'])]


def verify():
    for line in (HERE / 'SHA256SUMS').read_text().splitlines():
        expected_hash, path = line.split('  ', 1)
        check(driver.checksum(ROOT / path) == expected_hash, path)
    subprocess.run([sys.executable, '-B', driver.prior.DATA / 'verify.py'], cwd=ROOT, check=True)
    before, after = ([json.loads(r) for r in (HERE / p).read_bytes().splitlines()]
                     for p in ['before.jsonl', 'after.jsonl'])
    check(len(before) == len(after) == 23 and
          [i for i, pair in enumerate(zip(before, after), 1) if pair[0] != pair[1]]
          == [4, 6, 8, 10, 14, 22], 'original controls')
    for i in (3, 5, 7, 9):
        check(before[i]['extra'] == 1 and after[i]['extra'] == 0 and after[i]['receipt'] == 31
              and after[i]['next'] == 'cost_confirmation', 'original alert')
    check(before[13]['phase'] == 'unknown' and after[13]['replay'] == after[13]['resume'] == 'ready'
          and after[13]['warn'] is None and after[13]['drafts'] == 0, 'original replacement')
    check(before[21]['blocked'] == 'draft_conflict' and after[21]['askAuthor'] == 'waiting'
          and after[21]['reads'] == after[19]['reads'], 'original memory search')
    build = json.loads((HERE / 'build.json').read_bytes())
    with tempfile.TemporaryDirectory(dir=driver.LOCAL, prefix='r7-check-') as folder:
        base, work = Path(folder) / 'base', Path(folder) / 'candidate'
        driver.prior.prepare(base)
        driver.prepare(work)
        check(driver.sources(work) == build['sources'], 'candidate identity')
        old, new = driver.files(base), driver.files(work)
        changes = {p for p in old.keys() | new.keys()
                   if p.startswith('agent/lib/') and old.get(p) != new.get(p)}
        check(changes == set(driver.CHANGES), 'unexpected runtime change')
        delta = sum(len((work / p).read_bytes().splitlines()) -
                    len((base / p).read_bytes().splitlines()) for p in changes)
    cases = HERE / 'r7.jsonl'
    rows = [json.loads(line) for line in cases.read_bytes().splitlines()]
    check(rows == expected() * 3, 'R7 outcomes')
    batches = {k: dict(v, kernel=build['kernel']) for k, v in driver.BASE['batches'].items()}
    batches['r7'] = dict(kernel=build['kernel'], sha256=driver.checksum(cases), rows=len(rows))
    check(build['batches'] == batches, 'R6 observations or kernel mismatch')
    print(f'PASS R7: three rounds, nine R6 batches, runtime {delta:+d} lines')


if __name__ == '__main__':
    if sys.argv[1:]:
        raise SystemExit('offline verification takes no arguments')
    verify()
