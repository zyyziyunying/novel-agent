"""Reproduce a batch into a fresh .local directory. Never overwrite evidence."""
from pathlib import Path
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
RUN = ROOT / 'agent/tool/h8r4.py'
FIXED = ROOT / 'agent/tool/h85.py'


def batches():
    for arm in ('before', 'after'):
        for group in ('access', 'clock', 'history', 'cross'):
            key = arm + '-' + group
            yield arm, RUN, key, key
    for name in ('access_extra', 'scope', 'boundaries', 'single', 'ledger'):
        for prefix in ('first-', ''):
            key = prefix + name
            file = key
            if name == 'access_extra':
                file = 'access-' + prefix + 'extra'
            yield 'review', RUN, key, 'review/' + file
    yield 'review', RUN, 'middle-scope', 'review/middle-scope'
    for i, groups in enumerate((
        ('clocks', 'answers', 'reserves', 'sibling', 'history', 'edges'),
        ('time', 'cancel', 'history', 'round', 'cross'),
        ('round', 'history', 'time', 'supplement', 'publication'),
    ), 1):
        for group in groups:
            file = ('after-' if i == 1 else '') + group
            yield 'repairs', RUN, f'r{i}-{group}', f'r{i}/{file}'
    for group in ('baseline', 'projection', 'author', 'special', 'consistency', 'h7', 'repeat7'):
        yield 'fixed', FIXED, group, 'regression/' + group
    for group in ('functional', 'limits', 'recovery', 'h8', 'repeat8', 'story', 'exit'):
        yield 'candidate', RUN, group, 'regression/' + group


def main(args):
    if set(args) - {row[0] for row in batches()} or len(args) != len(set(args)):
        raise SystemExit('offline only: before after review repairs fixed candidate')
    local = ROOT / '.local'
    local.mkdir(exist_ok=True)
    if local.resolve() != local:
        raise ValueError('Invalid temporary root')
    data = Path(tempfile.mkdtemp(dir=local, prefix='h8r4-replay-'))
    print(data.relative_to(ROOT), flush=True)
    for batch, driver, mode, name in batches():
        if args and batch not in args:
            continue
        out = data / (name + '.jsonl')
        out.parent.mkdir(exist_ok=True)
        with out.open('xb') as target:
            subprocess.run([sys.executable, '-B', driver, mode], cwd=ROOT,
                           stdin=subprocess.DEVNULL, stdout=target, check=True)
        raw = out.read_bytes()
        print('OK', mode, len(raw.splitlines()), flush=True)
        if batch not in ('fixed', 'candidate') and raw != (HERE / out.relative_to(data)).read_bytes():
            raise ValueError(f'non-reproducible {name}')
    if not args:
        subprocess.run([sys.executable, '-B', HERE / 'verify.py', '--detail', '--data', data],
                       cwd=ROOT, check=True)


if __name__ == '__main__':
    main(sys.argv[1:])
