"""Build the isolated H8.5 comparison. Only named synthetic scenarios are allowed."""
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from urllib.parse import urljoin

import h84

ROOT = h84.ROOT
TESTS = Path('test/harness/h8/exit')
ARCHIVE = ROOT / 'docs/research/runs/2026-12-31-h85'
PLAN = '96b7e754c85891b190c92814f1570bb61ac80ed218bf4eabb2dd5336c65b1813'
DIRECT = {
    'baseline': 'tool/h8_baseline.dart',
    'projection': 'tool/h8_projection.dart',
    'author': 'test/harness/h8/author.dart',
    'special': 'test/harness/h8/evidence_cases.dart',
    'consistency': 'test/harness/h8/author_cases.dart',
}
RECOVERY = {'functional': 'cases', 'recovery': 'crash', 'limits': 'limits'}
PAIRS = {'h7': 7, 'h8': 8, 'repeat7': 7, 'repeat8': 8}
MODES = (*DIRECT, *RECOVERY, *PAIRS, 'story', 'exit', 'analyze')


def legacy(work):
    """Copy the format-7 package without loading any format-8 overlays."""
    app = work / 'agent'
    shutil.copytree(h84.AGENT / 'lib', app / 'lib')
    for filename in ('test/harness/h8/studio.dart', 'test/harness/h2/scenario.dart',
                     'test/harness/door.dart', 'test/story_test.dart',
                     'test/support/library_commands.dart', 'tool/h7_baseline.dart',
                     'tool/h7_retrieval_fixture.dart', 'tool/h8_evidence.dart'):
        (app / filename).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(h84.AGENT / filename, app / filename)
    original = ROOT / '.dart_tool/package_config.json'
    config = json.loads(original.read_text())
    for package in config['packages']:
        package['rootUri'] = (app.as_uri() + '/' if package['name'] == 'novel_agent'
                              else urljoin(original.as_uri(), package['rootUri']))
    packages = work / '.dart_tool/package_config.json'
    packages.parent.mkdir()
    packages.write_text(json.dumps(config))
    return app, packages


def assemble(work, mode):
    arm = PAIRS.get(mode, 8)
    app, packages = (legacy if arm == 7 else h84.assemble)(work)
    if arm == 8 and mode in PAIRS:
        # A stricter total deadline also bounds each preflight and reservation.
        clock = app / 'lib/src/continuation.dart'
        source = clock.read_text()
        old = 'const _lifeMs = 86400000,'
        if source.count(old) != 1:
            raise ValueError('unrecognized deadline')
        clock.write_text(source.replace(old, 'const _lifeMs = 10000,'))
    target = app / TESTS
    target.mkdir(exist_ok=True)
    group = 'pair' if mode in PAIRS else mode
    for template in sorted((h84.AGENT / TESTS).glob(group + '*.dart.in')):
        name = template.stem
        if name.startswith('pair_host'):
            if name != f'pair_host{arm}.dart':
                continue
            name = 'pair_host.dart'
        shutil.copyfile(template, target / name)
    return packages, target / (group + '.dart')


def run(mode, work):
    packages, script = assemble(work, mode)
    args = []
    if mode in PAIRS:
        kernel = work / 'pair.dill'
        subprocess.run(['dart', 'compile', 'kernel', '--no-link-platform',
                        f'--packages={packages}', '-o', kernel, script],
                       cwd=work, stdout=sys.stderr, check=True)
        script = kernel
        if mode.startswith('repeat'):
            args.append('repeat')
    return subprocess.run(['dart', '--disable-dart-dev', f'--packages={packages}',
                           script, *args], cwd=ROOT, stdin=subprocess.DEVNULL).returncode


def main(args):
    if len(args) != 1 or args[0] not in MODES:
        raise SystemExit('offline only: ' + ' | '.join(MODES))
    mode = args[0]
    if hashlib.sha256((ARCHIVE / 'cases.json').read_bytes()).hexdigest() != PLAN:
        raise ValueError('H8.5 case plan changed')
    if mode in DIRECT:
        return subprocess.run(['dart', '--disable-dart-dev', h84.AGENT / DIRECT[mode]],
                              cwd=ROOT, stdin=subprocess.DEVNULL).returncode
    if mode in RECOVERY:
        return h84.main([RECOVERY[mode]])
    local = ROOT / '.local'
    local.mkdir(exist_ok=True)
    if local.resolve() != local:
        raise ValueError('invalid local directory')
    if mode == 'analyze':
        for variant in ('h7', 'h8', 'story', 'exit'):
            with tempfile.TemporaryDirectory(dir=local, prefix='h85-') as tmp:
                work = Path(tmp)
                assemble(work, variant)
                shutil.copyfile(ROOT / 'analysis_options.yaml', work / 'analysis_options.yaml')
                subprocess.run(['dart', 'analyze', 'agent'], cwd=work, check=True)
        return 0
    with tempfile.TemporaryDirectory(dir=local, prefix='h85-') as tmp:
        return run(mode, Path(tmp))


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
