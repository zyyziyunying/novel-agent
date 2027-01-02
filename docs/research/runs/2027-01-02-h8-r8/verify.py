"""Recheck the R8 dispute timings and the unchanged R7 batches offline."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
sys.path.insert(0, str(ROOT / 'agent/tool'))
import h8r8 as driver


def check(ok, message):
    if not ok:
        raise ValueError(message)


def rows(name):
    return [json.loads(r) for r in (HERE / name).read_bytes().splitlines()]


def verify():
    for line in (HERE / 'SHA256SUMS').read_text().splitlines():
        expected_hash, path = line.split('  ', 1)
        check(driver.checksum(ROOT / path) == expected_hash, path)
    subprocess.run([sys.executable, '-B', driver.prior.DATA / 'verify.py'], cwd=ROOT, check=True)
    before, after = rows('before.jsonl'), rows('after.jsonl')
    check(len(before) == 15 and before[1]['draft'] == 'draft_conflict'
          and before[7]['ask'] == before[8]['ask'] == 'draft_conflict', 'original conflict')
    expected = before.copy()
    expected[1] = dict(before[0], timing='inFlight')
    for i in (7, 8):
        expected[i] = dict(before[i - 2], when='during')
    check(after == expected and after[1]['draft'] == after[1]['resume'] == 'ok'
          and after[7]['ask'] == after[8]['ask'] == 'ok', 'original controls')

    results = []
    for when in ('before', 'during', 'after', 'clear'):
        later = when == 'after'
        for term in ('陈默', '雨天'):
            hits = [100] if term == '陈默' else [99] if later else []
            results.append(dict(when=when, term=term, scanned=15 if when == 'during' else 16,
                                hits=hits, calls=4 if later else 5,
                                outcome='draft_conflict' if later else 'done' if hits else 'waiting'))
    check(rows('r8.jsonl') == results * 3, 'R8 outcomes')
    build = json.loads((HERE / 'build.json').read_bytes())
    driver.LOCAL.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=driver.LOCAL) as tmp:
        driver.prepare(Path(tmp))
        check(driver.sources(Path(tmp)) == build['sources'], 'R8 source drift')
    batches = {k: dict(v, kernel=build['kernel']) for k, v in driver.BASE['batches'].items()}
    batches['r8'] = dict(rows=24, kernel=build['kernel'], sha256=driver.checksum(HERE / 'r8.jsonl'))
    check(build['batches'] == batches, 'R7 observations or kernel mismatch')
    print('PASS R8: 15 controls, three rounds of eight cases, ten R7 batches')


if __name__ == '__main__':
    if sys.argv[1:]:
        raise SystemExit('offline verification takes no arguments')
    verify()
