"""Run one or all frozen offline batches into a fresh .local directory."""
import argparse
import gzip
from pathlib import Path
import subprocess
import sys
import tempfile

from regress import HERE, ROOT, local_root

REVIEWS = {'early': 'early', 'prior': 'clock-prior', 'review': 'final'}
MAIN = ('before', 'first', 'second', 'third')


def replay(batch=None):
    work = Path(tempfile.mkdtemp(dir=local_root(), prefix='d1-replay-'))
    print(work.relative_to(ROOT), flush=True)
    for mode in ([batch] if batch else [*MAIN, *REVIEWS]):
        target = work / (mode + '.jsonl')
        with target.open('xb') as stream:
            subprocess.run([sys.executable, '-B', ROOT / 'agent/tool/h8d1.py', mode],
                           cwd=ROOT, stdin=subprocess.DEVNULL, stdout=stream, check=True)
        if mode in REVIEWS:
            frozen = (HERE / 'review' / (REVIEWS[mode] + '.jsonl')).read_bytes()
        else:
            frozen = gzip.decompress((HERE / (mode + '.jsonl.gz')).read_bytes())
        if target.read_bytes() != frozen:
            raise ValueError(f'{mode} differs from the evidence')
        print('PASS', mode, len(frozen.splitlines()), 'byte-identical', flush=True)
    if not batch:
        subprocess.run([sys.executable, '-B', HERE / 'verify.py', '--probes-only', '--data', work],
                       cwd=ROOT, check=True, stdin=subprocess.DEVNULL)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('batch', nargs='?', choices=(*MAIN, *REVIEWS))
    replay(parser.parse_args().batch)
