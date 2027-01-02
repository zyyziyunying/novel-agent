"""Check answer citations and unchanged R8 results, using only local evidence."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
sys.path.insert(0, str(ROOT / 'agent/tool'))
import h8r9 as driver


def check(ok, message):
    if not ok:
        raise ValueError(message)


def rows(name):
    return [json.loads(r) for r in (HERE / name).read_bytes().splitlines()]


def verify():
    for line in (HERE / 'SHA256SUMS').read_text().splitlines():
        expected, path = line.split('  ', 1)
        check(driver.checksum(ROOT / path) == expected, path)
    subprocess.run([sys.executable, '-B', driver.prior.DATA / 'verify.py'], cwd=ROOT, check=True)
    for file in ('before.jsonl', 'after.jsonl'):
        controls = rows(file)
        check(len(controls) == 16 and
              {(r['path'], r['kind'], r['source'], r['chapter']) for r in controls} ==
              {(p, k, s, n) for p in ('host', 'port') for k in ('answer', 'draft')
               for s in ('memory', 'prose') for n in (99, 100)}, file)
        for r in controls:
            mapped = file == 'after.jsonl' or r['kind'] == 'draft'
            check(r['ref'] == 'lead/e1-1' and r['live'] == r['reopened'] == mapped, file)
    expected = dict(prose=[['prose', 100]], memory=[['memory', 100]], fact=[['fact', 100]],
                    history=[['prose', 2]], multiple=[['prose', 98], ['prose', 100]], empty=[],
                    revoke=[['prose', 100]], changed=[['memory', 100]])
    check(rows('r9.jsonl') == [dict(kind=k, locations=v, blocked=k in ('revoke', 'changed'))
                               for k, v in expected.items()] * 3, 'R9 outcomes')
    build = json.loads((HERE / 'build.json').read_bytes())
    driver.LOCAL.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=driver.LOCAL) as tmp:
        driver.prepare(Path(tmp))
        check(driver.sources(Path(tmp)) == build['sources'], 'R9 source drift')
    batches = {k: dict(v, kernel=build['kernel']) for k, v in driver.BASE['batches'].items()}
    batches['r9'] = dict(rows=24, kernel=build['kernel'], sha256=driver.checksum(HERE / 'r9.jsonl'))
    check(build['batches'] == batches, 'R8 observations or kernel mismatch')
    print('PASS R9: 16 controls, three rounds of eight cases, eleven R8 batches')


if __name__ == '__main__':
    if sys.argv[1:]:
        raise SystemExit('offline verification takes no arguments')
    verify()
