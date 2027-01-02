"""Re-run the compatibility backend and frozen H8.5 paired control separately."""
import gzip
import importlib.util
import tempfile
from collections import Counter
from pathlib import Path
import subprocess
import sys

HERE = Path(__file__).resolve().parent
R4 = HERE.parent / '2027-01-02-h8-r4'
ROOT = HERE.parents[3]
spec = importlib.util.spec_from_file_location('old_replay', R4 / 'replay.py')
old = importlib.util.module_from_spec(spec)
spec.loader.exec_module(old)


def batches():
    for group, driver, mode, file in old.batches():
        if group == 'before' or mode.startswith(('first-', 'middle-')):
            continue
        yield group, driver, mode, file


def run(dest, groups):
    for group, driver, mode, file in batches():
        if group not in groups:
            continue
        target = dest / (file + '.jsonl')
        target.parent.mkdir(exist_ok=True, parents=True)
        with target.open('xb') as stream:
            subprocess.run([sys.executable, '-B', driver, mode], cwd=ROOT,
                           check=True, stdin=subprocess.DEVNULL, stdout=stream)
        if group not in ('fixed', 'candidate') and target.read_bytes() != (R4 / (file + '.jsonl')).read_bytes():
            raise ValueError(f'non-reproducible {mode}')
        print(group, mode, len(target.read_bytes().splitlines()), flush=True)


def verify(data=None):
    counts = Counter()
    with tempfile.TemporaryDirectory(dir=local_root(), prefix='d1-verify-') as tmp:
        work = Path(tmp)
        for group, _, _, file in batches():
            name = file + '.jsonl'
            raw = ((data / name).read_bytes() if data else
                   gzip.decompress((HERE / 'compatibility' / (name + '.gz')).read_bytes()))
            if group in ('fixed', 'candidate'):
                out = work / name
                out.parent.mkdir(exist_ok=True)
                out.write_bytes(raw)
            elif raw != (R4 / name).read_bytes():
                raise ValueError(f'incompatible {name}')
            counts[file.partition('/')[0] if group == 'repairs' else group] += len(raw.splitlines())
        if counts != dict(after=612, review=80, r1=106, r2=155, r3=343, fixed=532, candidate=284):
            raise ValueError(counts)
        subprocess.run([sys.executable, '-B', HERE.parent / '2026-12-31-h85/verify.py',
                        '--data', work / 'regression'], cwd=ROOT, check=True,
                       stdin=subprocess.DEVNULL)
    print('PASS compatibility', dict(counts), sum(counts.values()), flush=True)


def local_root():
    local = ROOT / '.local'
    local.mkdir(exist_ok=True)
    if local.resolve() != local:
        raise ValueError('Invalid temporary root')
    return local


if __name__ == '__main__':
    if len(sys.argv) != 1:
        raise SystemExit('offline only')
    with_dir = Path(tempfile.mkdtemp(prefix='d1-compat-', dir=local_root()))
    print(with_dir.relative_to(ROOT), flush=True)
    run(with_dir, ['after', 'review', 'repairs', 'fixed', 'candidate'])
    verify(with_dir)
