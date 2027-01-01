"""Offline R2 comparison. Build both arms from the pinned, disposable R1 host."""
import hashlib
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import h8r1 as prior

ROOT = prior.ROOT
AGENT = ROOT / 'agent'
LAYER = AGENT / 'tool/h8r2'
PLAN = ROOT / 'docs/research/runs/2027-01-01-h8-r2/cases.json'
TESTS = Path('test/harness/h8/second')
GROUPS = ('time', 'cancel', 'history')
PROBES = [f'{arm}-{group}' for arm in ('before', 'after') for group in (*GROUPS, 'round')]
R1 = ['r1-' + name for name in prior.GROUPS]
MODES = [*PROBES, *R1, *prior.GATES, 'cross']
PATCHES = dict(dispatch='replay_window', time='continuation', event='continuation', send='checkpoint_step',
               author='author_run', session='checkpoint_session', library='sqlite_library')
PINS = {
    'replay_window': 'f7420c4cfb3049c50b57d4d96a0705b45da360dd7c7f9099ace9cc95b772f795',
    'continuation': '3d148d847a3502b5ed1a982a69c6bf9e5b42289495cae655fb3c6aafab0e0d2a',
    'checkpoint_step': '920d919ca17a08053d5a6c1eb81bd4dbfeb2646b215d378d1a99c6a44b2d4640',
    'author_run': '17d7f193dc1e1599784357af53d8e01a4d3fdf63b84bd3268baae308c1e09ac2',
    'checkpoint_session': 'd1e5b7b495cadc813c285623b52f333b5bdb9dd2b8483ce7bb218b727d00fbb0',
    'reconciliation': '6b589ecad7092c46edf23244469fa6befb490c5bcff11e607d18d9db6befd653',
    'sqlite_library': '8afb3575c5b67fc9f241237aa390fea4b41921ea6b30fdc36abd4101f97c5ec3',
}


def assemble(work, mode):
    base = ('functional' if mode in PROBES or mode == 'cross' else
            mode.replace('r1-', 'after-') if mode in R1 else mode)
    config, script = prior.assemble(work, base)
    src = work / 'agent/lib/src'
    for name, expected in PINS.items():
        data = (src / (name + '.dart')).read_bytes()
        if name == 'continuation' and base in ('h8', 'repeat8'):
            data = data.replace(b'const _lifeMs = 10000,', b'const _lifeMs = 86400000,')
        if hashlib.sha256(data).hexdigest() != expected:
            raise ValueError('R1 input changed: ' + name)
    if not mode.startswith('before-'):
        for stem, name in PATCHES.items():
            subprocess.run(['patch', '-s', '-f', '-F', '0', src / (name + '.dart'),
                            LAYER / (stem + '.patch')], cwd=src, check=True,
                           stdin=subprocess.DEVNULL)
        for template in LAYER.glob('*.dart.in'):
            shutil.copyfile(template, src / template.stem)
    if mode in PROBES or mode == 'cross':
        group = mode.split('-')[-1]
        script = work / 'agent' / TESTS / (group + '.dart')
        script.parent.mkdir()
        shutil.copyfile(AGENT / TESTS / (script.name + '.in'), script)
        if group == 'cross':
            shutil.copyfile(AGENT / TESTS / 'cancel.dart.in', script.with_name('cancel.dart'))
        if group == 'round':
            shutil.copyfile(AGENT / TESTS / 'history.dart.in', script.with_name('history.dart'))
    return config, script


def run(work, mode, analyze=False):
    config, script = assemble(work, mode)
    if analyze:
        shutil.copyfile(ROOT / 'analysis_options.yaml', work / 'analysis_options.yaml')
        return subprocess.run(['dart', 'analyze', 'agent'], cwd=work, check=True).returncode
    args = ['repeat'] if mode == 'repeat8' else []
    if mode == 'r1-reserves':
        args.append(prior.kernel(work, config, work / 'agent' / prior.h84.TESTS / 'crash.dart'))
    if mode in ('after-cancel', 'after-history'):
        args.append('extra')
    if mode in (*PROBES, *R1, 'cross', 'h8', 'repeat8', 'recovery'):
        script = prior.kernel(work, config, script)
    return subprocess.run(['dart', '--disable-dart-dev', f'--packages={config}', script, *args],
                          cwd=ROOT, stdin=subprocess.DEVNULL).returncode


def main(args):
    if len(args) != 1 or args[0] not in (*MODES, 'analyze'):
        raise SystemExit('offline only: ' + ' | '.join([*MODES, 'analyze']))
    if hashlib.sha256(PLAN.read_bytes()).hexdigest() != '1159e91c38a3a406f49e7121c6a7227836576b515d2817f8c4f8e2ee54845073':
        raise ValueError('H8-R2 case plan changed')
    local = ROOT / '.local'
    local.mkdir(exist_ok=True)
    if local.resolve() != local:
        raise ValueError('Invalid temporary root')
    analyze = args[0] == 'analyze'
    for mode in ([*PROBES, *R1, 'cross', 'h8', 'story', 'exit'] if analyze else args):
        with tempfile.TemporaryDirectory(dir=local, prefix='h8r2-') as tmp:
            code = run(Path(tmp), mode, analyze)
            if code:
                return code
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
