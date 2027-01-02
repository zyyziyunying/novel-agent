"""Offline H8-R3: same fixtures against an exact R2 host and a disposable overlay."""
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import h8r2 as prior

ROOT, AGENT = prior.ROOT, prior.AGENT
PLAN = ROOT / 'docs/research/runs/2027-01-01-h8-r3/cases.json'
PLAN_SHA = '7f6358cd35d905b0ab0611df5f77022d2d8be930db10e227aec3a4bb044d384d'
LAYER = AGENT / 'tool/h8r3'
TESTS = Path('test/harness/h8/third')
GROUPS = ('round', 'history', 'time')
PROBES = [arm + '-' + group for arm in ('before', 'after') for group in GROUPS]
R2 = {'r2-' + name: 'after-' + name for name in (*prior.GROUPS, 'round')}
R2['r2-cross'] = 'cross'
EXTRAS = ('supplement', 'publication', 'first-supplement', 'first-publication')
REVIEW = PLAN.parent / 'review'
MODES = [*EXTRAS, *PROBES, *R2, *prior.R1, *prior.prior.GATES]
PINS = {
    'continuation': 'bf877deb57c47c7b37b6339d09dd57be4aa491ee71bb09d3ba2c463be03e4851',
    'checkpoint_session': 'a592e099028e1bccb28fad85edd95a84de8d06d65d787a1139925ae18c18e6ef',
    'sqlite_library': 'e6413a7b3a3e0ef2940d24149c1f9c0fa970e408126ab829f0b228abdc9b133d',
    'replay_window': '977bc01ab6e5ff603e374be62469cb78f0c973a74a849db98c1ab765536acfdb',
    'child_control': '6dadddbc98343e3ce5a97818f244ff3f4d55fbf6dde14131d9455bffc20e34c7',
    'checkpoint_journal': '154cd045d116aef3824b06b887c698cfeab3023444755991bea7fead9b77aea1',
    'author_run': '7d8d3b7651d9de1437963400759e2fd5aca824a2fa32210877d88ae23f1e3bbc',
    'reconciliation': '6b589ecad7092c46edf23244469fa6befb490c5bcff11e607d18d9db6befd653',
    'checkpoint_step': 'c2a858ddac7a576980316979e40f2bdb5903fd94c68c707972b433547230c3a9',
}


def assemble(work, mode):
    base = 'functional' if mode in PROBES or mode in EXTRAS else R2.get(mode, mode)
    packages, script = prior.assemble(work, base)
    src = work / 'agent/lib/src'
    for name, expected in PINS.items():
        target = src / (name + '.dart')
        data = target.read_bytes()
        if name == 'continuation' and base in ('h8', 'repeat8'):
            data = data.replace(b'const _lifeMs = 10000,', b'const _lifeMs = 86400000,')
        if hashlib.sha256(data).hexdigest() != expected:
            raise ValueError('R2 source changed: ' + name)
        if not mode.startswith('before-'):
            patch = LAYER / (name + '.patch')
            if patch.exists():
                subprocess.run(['patch', '-s', '-f', '-F', '0', target, patch],
                               cwd=src, check=True, stdin=subprocess.DEVNULL)
    if not mode.startswith('before-'):
        shutil.copyfile(LAYER / 'finalization.dart.in', src / 'finalization.dart')
        version = 'first' if mode.startswith('first-') else 'final'
        if version == 'first':
            # Recreate the review snapshot only in the disposable package.
            subprocess.run(['patch', '-s', '-f', '-F', '0', '-p0', '-i', REVIEW / 'initial.patch'],
                           cwd=src, check=True, stdin=subprocess.DEVNULL)
        for name, pins in json.loads((REVIEW / 'hosts.json').read_bytes()).items():
            data = (src / name).read_bytes()
            if name == 'continuation.dart' and base in ('h8', 'repeat8'):
                data = data.replace(b'const _lifeMs = 10000,', b'const _lifeMs = 86400000,')
            if hashlib.sha256(data).hexdigest() != pins[version]:
                raise ValueError('assembled host drift: ' + name)
    if mode in PROBES or mode in EXTRAS:
        target = work / 'agent' / TESTS
        target.mkdir()
        group = mode.split('-')[-1]
        for template in (AGENT / TESTS).glob(group + '*.dart.in'):
            shutil.copyfile(template, target / template.stem)
        script = target / (group + '.dart')
    return packages, script


def run(work, mode, analyze=False):
    packages, script = assemble(work, mode)
    if analyze:
        shutil.copyfile(ROOT / 'analysis_options.yaml', work / 'analysis_options.yaml')
        subprocess.run(['dart', 'analyze', 'agent'], cwd=work, check=True)
        return
    args = [mode.split('-')[0]] if mode in PROBES else []
    if mode == 'repeat8':
        args.append('repeat')
    if mode in ('r2-cancel', 'r2-history'):
        args.append('extra')
    if mode == 'r1-reserves':
        args.append(prior.prior.kernel(work, packages, work / 'agent' / prior.prior.h84.TESTS / 'crash.dart'))
    if mode not in ('functional', 'limits', 'story', 'exit'):
        script = prior.prior.kernel(work, packages, script)
    subprocess.run(['dart', '--disable-dart-dev', f'--packages={packages}', script, *args],
                   cwd=ROOT, stdin=subprocess.DEVNULL, check=True)


def main(args):
    if len(args) != 1 or args[0] not in (*MODES, 'analyze'):
        raise SystemExit('offline only: ' + ' | '.join([*MODES, 'analyze']))
    if hashlib.sha256(PLAN.read_bytes()).hexdigest() != PLAN_SHA:
        raise ValueError('R3 plan changed')
    local = ROOT / '.local'
    local.mkdir(exist_ok=True)
    if local.resolve() != local:
        raise ValueError('invalid temporary root')
    analyze = args[0] == 'analyze'
    for mode in MODES if analyze else args:
        with tempfile.TemporaryDirectory(dir=local, prefix='h8r3-') as tmp:
            run(Path(tmp), mode, analyze)


if __name__ == '__main__':
    main(sys.argv[1:])
