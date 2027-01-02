"""Check the unmodified H7/H8 archives. Local archived receipts only."""
from pathlib import Path
import hashlib
import subprocess
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]


def check(recompute=False):
    n = 0
    folders = (sorted(HERE.parent.glob('2026-12-31-h7*')) +
               sorted(HERE.parent.glob('2026-12-31-cache-free-02*')) +
               sorted(HERE.parent.glob('2026-12-31-h8*')) +
               [HERE.parent / f'2027-01-01-h8-r{i}' for i in range(1, 4)])
    for path in folders:
        lines = (path / 'SHA256SUMS').read_text().splitlines()
        for line in lines:
            want, name = line.split(None, 1)
            if hashlib.sha256((ROOT / name).read_bytes()).hexdigest() != want:
                raise ValueError(name)
        n += len(lines)
        if recompute:
            for script in ('verify.py', 'check_tampering.py'):
                if script == 'verify.py' or (path / script).exists():
                    subprocess.run([sys.executable, '-B', path / script], cwd=ROOT, check=True,
                                   input=(path / 'free.json').read_bytes()
                                   if path.name == '2026-12-31-cache-free-02' else b'')
        print('PASS', path.name, len(lines), flush=True)
    if (len(folders), n) != (21, 423):
        raise ValueError((len(folders), n))


if __name__ == '__main__':
    check(recompute=True)
