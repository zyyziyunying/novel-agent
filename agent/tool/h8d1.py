"""Offline H8-D1 runs, isolated overlays on the previously frozen R4 build."""
from pathlib import Path
import json
import shutil
import subprocess
import sys
import tempfile

import h8r4 as r4

ROOT, AGENT = r4.ROOT, r4.AGENT
DATA = ROOT / 'docs/research/runs/2027-01-02-h8-d1'
LAYER = AGENT / 'tool/h8d1'
TESTS = Path('test/harness/h8/d1')
GROUPS = ('first', 'second', 'third')
MODES = ('before', *GROUPS, 'review', 'early', 'prior')
kernel = r4.prior.prior.prior.kernel


PLAN_SHA = 'd24a54e8a70e9a0c18fcb55c69bdf99140b0612488a7ec6e97f73a3aef953eaa'
HOSTS_SHA = '4a978abda192e689e98c4eb96573352e9def7f257aa0be40dc615734615c0b1e'
EARLY_SHA = 'edcd8e8167fbf596e81ea2b6ea9d1a24b66a4cef362b4b6ab3dca92da9a3c070'
PRIOR_PATCH = 'bdf3ad8dc9a93bc2ed361f632743857113b17b9fddd487397810c7e4370440f3'
PRIOR_STEP = '57c11ea86a2d45639ca1b6946bf38a5c57001181d86f8bce8e1185d11cdb11ca'


def check_plan():
    plan = DATA / 'cases.json'
    if r4.digest(plan) != PLAN_SHA or r4.digest(DATA / 'hosts.json') != HOSTS_SHA:
        raise ValueError('D1 plan or assembly drift')
    cases = json.loads(plan.read_bytes())
    if r4.digest(r4.DATA / 'SHA256SUMS') != cases['prior']:
        raise ValueError('R4 snapshot changed')
    for name, checksum in cases['plans'].items():
        if r4.digest(DATA / (name + '.json')) != checksum:
            raise ValueError('Unregistered test input: ' + name)


def assemble(work, mode):
    check_plan()
    config, _ = r4.assemble(work, 'functional')
    app = work / 'agent'
    src = app / 'lib/src'
    target = app / TESTS
    target.mkdir()

    def check(index):
        for name, expected in json.loads((DATA / 'hosts.json').read_bytes()).items():
            path = src / name
            if (r4.digest(path) if path.exists() else None) != expected[index]:
                raise ValueError('Unexpected assembled source: ' + name)

    check(0)
    group = {'before': 'first', 'early': 'review', 'prior': 'review'}.get(mode, mode)
    for test in (AGENT / TESTS).glob(group + '*.dart.in'):
        shutil.copyfile(test, target / test.stem)
    if mode != 'before':
        for patch in sorted(LAYER.rglob('*.patch')):
            host = src / patch.relative_to(LAYER).with_suffix('.dart')
            subprocess.run(['patch', '-s', '-f', '-F', '0', host, patch],
                           cwd=src, check=True, stdin=subprocess.DEVNULL)
        for template in LAYER.glob('*.dart.in'):
            shutil.copyfile(template, src / template.stem)
        check(1)
        if mode == 'early':
            early = DATA / 'review/early.patch'
            if r4.digest(early) != EARLY_SHA:
                raise ValueError('Unknown review build')
            subprocess.run(['patch', '-s', '-f', '-F', '0', '-p1', '-i', early],
                           cwd=src, check=True, stdin=subprocess.DEVNULL)
            check(2)
        if mode == 'prior':
            patch = DATA / 'review/clock-prior.patch'
            if r4.digest(patch) != PRIOR_PATCH:
                raise ValueError('Unknown clock regression build')
            host = src / 'checkpoint_step.dart'
            subprocess.run(['patch', '-s', '-f', '-F', '0', host, patch],
                           cwd=src, check=True, stdin=subprocess.DEVNULL)
            if r4.digest(host) != PRIOR_STEP:
                raise ValueError('Clock regression source drift')
        fixture = target.parent / 'recovery/cases.dart'
        fixture.write_text(fixture.read_text().replace('sql.userVersion == 8', 'sql.userVersion == 9'))
    return config, target / (group + '.dart')


def run(work, mode, analyze=False):
    config, script = assemble(work, mode)
    if analyze:
        shutil.copyfile(ROOT / 'analysis_options.yaml', work / 'analysis_options.yaml')
        subprocess.run(['dart', 'analyze', '--fatal-infos', 'agent'], cwd=work, check=True)
        return
    if mode in ('third', 'review', 'early', 'prior'):
        script = kernel(work, config, script)
    subprocess.run(['dart', '--disable-dart-dev', f'--packages={config}', script,
                    'before' if mode == 'before' else 'after'],
                   cwd=ROOT, stdin=subprocess.DEVNULL, check=True)


def main(args):
    if len(args) != 1 or args[0] not in (*MODES, 'analyze'):
        raise SystemExit('offline only: ' + ' | '.join([*MODES, 'analyze']))
    local = ROOT / '.local'
    local.mkdir(exist_ok=True)
    if local.resolve() != local:
        raise ValueError('invalid temporary root')
    analyze = args[0] == 'analyze'
    for mode in MODES if analyze else args:
        with tempfile.TemporaryDirectory(dir=local, prefix='h8d1-') as tmp:
            run(Path(tmp), mode, analyze)


if __name__ == '__main__':
    main(sys.argv[1:])
