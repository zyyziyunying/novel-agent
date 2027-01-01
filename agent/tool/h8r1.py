"""Run the same synthetic probes with the frozen H8 host and the R1 overlay."""
import hashlib
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import h84
import h85

ROOT = h84.ROOT
PLAN = ROOT / 'docs/research/runs/2027-01-01-h8-r1/cases.json'
LAYER = h84.AGENT / 'tool/h8r1'
PROBES = Path('test/harness/h8/repair')
GROUPS = ('clocks', 'answers', 'reserves', 'sibling', 'history', 'edges')
GATES = ('functional', 'limits', 'recovery', 'h8', 'repeat8', 'story', 'exit')
MODES = [arm + '-' + group for arm in ('before', 'after') for group in GROUPS]
# Hash the derived H8.4 package before applying any further changes.
PINS = {
    'continuation': '05fb4d934c9c3b745617f23ab1c1199d4e2f30c1ecaff0ac04034cdf08917f8f',
    'author_run': '6b7ef3778073535e09353196043318351ab3832e9f1728ba7e343fe6edbcfa0d',
    'sqlite_changes': '502ce2302790a18f32d2873f253b1cdb86615a6376c8d1e863aba8e48f76b8a5',
    'story_nodes': 'dd1388fb823d3c493b3a26d71c6d755b442c05bdac5aa6420d90eb22bfddd8f6',
    'sqlite_library': '6d6241427ab5767db124e2673cf8eb66606eb9ed0e2d0066c3582e4d2f37bad4',
    'checkpoint_step': 'cca25810274322a6c7236b8bf327824fac44ebf73fc03263d367b9858faed1dc',
    'checkpoint_session': 'cb12d95c54da1317fd4d265f5218b190d8de22d41f68468dc52bc51fc8223bd2',
}


def validate(src, paired):
    for name, expected in PINS.items():
        data = (src / (name + '.dart')).read_bytes()
        if paired and name == 'continuation':
            data = data.replace(b'const _lifeMs = 10000,', b'const _lifeMs = 86400000,')
        if hashlib.sha256(data).hexdigest() != expected:
            raise ValueError(f'Unexpected input: {name}')


def apply_layer(src):
    # Apply the receipt patch against its exact original offsets before
    # changing any lines earlier in continuation.dart.
    for stem in [*PINS, 'clocks']:
        patch = LAYER / (stem + '.patch')
        name = 'continuation' if stem == 'clocks' else stem
        subprocess.run(['patch', '-s', '-f', '-F', '0', src / (name + '.dart'), patch],
                       cwd=src, check=True, stdin=subprocess.DEVNULL)
    shutil.copyfile(LAYER / 'reconciliation.dart.in', src / 'reconciliation.dart')


def assemble(work, mode):
    if mode in ('h8', 'repeat8', 'story', 'exit'):
        packages, script = h85.assemble(work, mode)
        app = work / 'agent'
    else:
        app, packages = h84.assemble(work)
        script = app / h84.TESTS / (h85.RECOVERY.get(mode, mode) + '.dart')
    src = app / 'lib/src'
    validate(src, mode in h85.PAIRS)
    if not mode.startswith('before-'):
        apply_layer(src)
    if mode in MODES:
        group = mode.split('-')[1]
        target = app / PROBES
        target.mkdir()
        for template in (h84.AGENT / PROBES).glob(group + '*.dart.in'):
            shutil.copyfile(template, target / template.stem)
        if group == 'history':
            shutil.copyfile(h84.AGENT / PROBES / 'answers.dart.in', target / 'answers.dart')
        script = target / (group + '.dart')
    return packages, script


def kernel(work, config, script):
    result = work / (script.stem + '.dill')
    subprocess.run(['dart', 'compile', 'kernel', '--no-link-platform',
                    f'--packages={config}', '-o', result, script], cwd=work,
                   stdin=subprocess.DEVNULL, stdout=sys.stderr, check=True)
    return result


def run(work, mode, analyze=False):
    packages, script = assemble(work, mode)
    if analyze:
        shutil.copyfile(ROOT / 'analysis_options.yaml', work / 'analysis_options.yaml')
        return subprocess.run(['dart', 'analyze', 'agent'], cwd=work, check=True).returncode
    args = ['repeat'] if mode == 'repeat8' else []
    if mode.endswith('-reserves'):
        args.append(kernel(work, packages, work / 'agent' / h84.TESTS / 'crash.dart'))
    if mode.endswith(('-reserves', '-answers', '-history', '-edges')) or mode in ('h8', 'repeat8', 'recovery'):
        script = kernel(work, packages, script)
    return subprocess.run(['dart', '--disable-dart-dev', f'--packages={packages}', script, *args],
                          cwd=ROOT, stdin=subprocess.DEVNULL).returncode


def main(args):
    if len(args) != 1 or args[0] not in (*MODES, *GATES, 'analyze'):
        raise SystemExit('offline only: ' + ' | '.join([*MODES, *GATES, 'analyze']))
    if hashlib.sha256(PLAN.read_bytes()).hexdigest() != '11a855a4942007b93cf80f0c978a49abe3e9ecda4797bf2d220267885af236ec':
        raise ValueError('H8-R1 case plan changed')
    base = ROOT / '.local'
    base.mkdir(exist_ok=True)
    if base.resolve() != base:
        raise ValueError('Invalid temporary root')
    analyze = args[0] == 'analyze'
    targets = [*MODES, 'h8', 'story', 'exit'] if analyze else args
    for mode in targets:
        with tempfile.TemporaryDirectory(dir=base, prefix='h8r1-') as tmp:
            code = run(Path(tmp), mode, analyze)
            if code:
                return code
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
