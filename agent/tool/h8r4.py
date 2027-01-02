"""H8-R4 synthetic transition matrix. Only create new, isolated repositories."""
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import h8r3 as prior

ROOT, AGENT = prior.ROOT, prior.AGENT
DATA = ROOT / 'docs/research/runs/2027-01-02-h8-r4'
PLAN_SHA = 'e7e3ce00d8e7d83b5af5ce41e458e2920fef9a6b13d863b8c752711298ad3a82'
HOSTS_SHA = '92ae4c6a5cf82c4e8930e461cf9a8a97db7f68bdf5a30be22b038af05bd23216'
LAYER = AGENT / 'tool/h8r4'
TESTS = Path('test/harness/h8/fourth')
GROUPS = ('access', 'history', 'clock', 'cross')
PROBES = {f'{arm}-{group}': group for arm in ('before', 'after') for group in GROUPS}
R3 = {'r3-' + g: 'after-' + g for g in prior.GROUPS}
R3.update({'r3-' + name: name for name in ('supplement', 'publication')})
GATES = (*prior.R2, *prior.prior.R1, *prior.prior.prior.GATES)
REVIEW = {'scope': 'scope', 'single': 'cross', 'boundaries': 'cross', 'ledger': 'history',
          'access_extra': 'access_extra'}
EXTRAS = {prefix + key: value for key, value in REVIEW.items() for prefix in ('first-', '')}
EXTRAS['middle-scope']='scope'
MODES = (*EXTRAS, *PROBES, *R3, *GATES)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def assemble(work, mode):
    base = 'functional' if mode in PROBES or mode in EXTRAS else R3.get(mode, mode)
    config, script = prior.assemble(work, base)
    src = work / 'agent/lib/src'
    # R3 validates its own ten inputs. Include the ordinary material
    # provider and the evidence window in the R4 pins as well.
    pins = DATA / 'hosts.json'
    if digest(pins) != HOSTS_SHA:
        raise ValueError('Unknown host manifest')
    hosts = json.loads(pins.read_bytes())
    def check(version):
        for file, hashes in hosts.items():
            raw = (src / file).read_bytes()
            if file == 'continuation.dart' and base in ('h8', 'repeat8'):
                raw = raw.replace(b'const _lifeMs = 10000,', b'const _lifeMs = 86400000,')
            if hashlib.sha256(raw).hexdigest() != hashes[version]:
                raise ValueError(f'{version} host drift: {file}')
    check('r3')
    if not mode.startswith('before-'):
        for file in hosts:
            patch = LAYER / Path(file).with_suffix('.patch')
            subprocess.run(['patch', '-s', '-f', '-F', '0', src / file, patch],
                           cwd=src, check=True, stdin=subprocess.DEVNULL)
        check('final')
    if mode.startswith(('first-', 'middle-')):
        name = 'access-first' if mode == 'first-access_extra' else 'initial'
        if mode == 'middle-scope':
            name = 'middle'
        subprocess.run(['patch', '-s', '-f', '-F', '0', '-p1', '-i',
                        DATA / 'review' / (name + '.patch')], cwd=src, check=True,
                       stdin=subprocess.DEVNULL)
        check(name)
    if mode in PROBES or mode in EXTRAS:
        target = work / 'agent' / TESTS
        target.mkdir()
        group = PROBES.get(mode) or EXTRAS[mode]
        for template in (AGENT / TESTS).glob(group + '*.dart.in'):
            shutil.copyfile(template, target / template.stem)
        script = target / (group + '.dart')
    return config, script


def run(work, mode, analyze=False):
    config, script = assemble(work, mode)
    if analyze:
        shutil.copyfile(ROOT / 'analysis_options.yaml', work / 'analysis_options.yaml')
        subprocess.run(['dart', 'analyze', '--fatal-infos', 'agent'], cwd=work, check=True)
        return
    args = [mode.split('-')[0]] if mode in PROBES else []
    if mode.removeprefix('first-') in ('single', 'boundaries', 'ledger'):
        args.append(mode.removeprefix('first-'))
    if mode in R3 and R3[mode].startswith('after-'):
        args.append('after')
    if mode == 'repeat8':
        args.append('repeat')
    if mode in ('r2-cancel', 'r2-history'):
        args.append('extra')
    kernel = prior.prior.prior.kernel
    if mode == 'r1-reserves':
        args.append(kernel(work, config, work / 'agent' / prior.prior.prior.h84.TESTS / 'crash.dart'))
    if mode not in ('functional', 'limits', 'story', 'exit'):
        script = kernel(work, config, script)
    subprocess.run(['dart', '--disable-dart-dev', f'--packages={config}', script, *args],
                   cwd=ROOT, stdin=subprocess.DEVNULL, check=True)


def main(args):
    if len(args) != 1 or args[0] not in (*MODES, 'analyze'):
        raise SystemExit('offline only: ' + ' | '.join([*MODES, 'analyze']))
    if digest(prior.PLAN) != prior.PLAN_SHA:
        raise ValueError('R3 plan changed')
    plan = DATA / 'cases.json'
    if digest(plan) != PLAN_SHA:
        raise ValueError('R4 plan changed')
    for group, want in json.loads(plan.read_bytes())['groups'].items():
        if digest(DATA / f'{group}.json') != want:
            raise ValueError(f'R4 cases changed: {group}')
    local = ROOT / '.local'
    local.mkdir(exist_ok=True)
    if local.resolve() != local:
        raise ValueError('invalid temporary root')
    analyze = args[0] == 'analyze'
    for mode in MODES if analyze else args:
        with tempfile.TemporaryDirectory(dir=local, prefix='h8r4-') as tmp:
            run(Path(tmp), mode, analyze)


if __name__ == '__main__':
    main(sys.argv[1:])
