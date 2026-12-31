"""H8.4 isolated, synthetic-only build. No endpoint, site or credential input."""
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from urllib.parse import urljoin

ROOT = Path(__file__).resolve().parents[2]
AGENT = ROOT / 'agent'
LAYER = AGENT / 'tool/h84'
TESTS = Path('test/harness/h8/recovery')
PINS = {
    'model_store': '9a0bc0ba96fe32f7eb456c4b2aebf1b5fd6668b3d4e1922dd404a447f3524ca4',
    'sqlite_library': '4276a3a678b2155c391bb6118ac66cb404291428a060c54ffe762ae4933f4a15',
    'author_run': '4ac2adf0fea2053bcaeed28689e729692d9a3fdc53c42754322af1b919480522',
    'author_store': '7946c99fbeb37c53dce898c73b52c3c6f44784a6266026c6bf9d76cbd5e0d240',
    'checkpoint_journal': '6f942207a3033779b7fb3b485090249ec16b8572c43f68d945c59026edfa0392',
    'checkpoint_session': 'ea180044f9b962ee2805a7f3aca1da9a98a47c15d1e70b1f81c7bb9131a0a9e8',
    'checkpoint_step': 'bdeae494bbb779c2bb47015484fd10cfb139b227f38659e69771aa4294d5c2d5',
}


def assemble(work):
    # Dart's private storage extensions belong to a single library. Overlay
    # the pinned inputs in a disposable package, never the source tree.
    app = work / 'agent'
    src = app / 'lib/src'
    shutil.copytree(AGENT / 'lib', app / 'lib')
    for name, sha in PINS.items():
        target = src / (name + '.dart')
        if hashlib.sha256(target.read_bytes()).hexdigest() != sha:
            raise ValueError(f'Frozen source changed: {name}')
        subprocess.run(['patch', '-s', '-f', '-F', '0', target, LAYER / (name + '.patch')],
                       cwd=src, check=True, stdin=subprocess.DEVNULL)
    for template in LAYER.glob('*.dart.in'):
        shutil.copyfile(template, src / template.stem)
    for template in (AGENT / TESTS).glob('*.dart.in'):
        (app / TESTS).mkdir(parents=True, exist_ok=True)
        shutil.copyfile(template, app / TESTS / template.stem)
    for filename in ('test/harness/h8/studio.dart', 'test/harness/h2/scenario.dart',
                     'test/harness/door.dart', 'test/story_test.dart',
                     'test/support/library_commands.dart', 'tool/h7_baseline.dart',
                     'tool/h7_retrieval_fixture.dart', 'tool/h8_evidence.dart'):
        (app / filename).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(AGENT / filename, app / filename)

    original = ROOT / '.dart_tool/package_config.json'
    config = json.loads(original.read_text())
    for entry in config['packages']:
        if entry['name'] == 'novel_agent':
            entry['rootUri'] = app.as_uri() + '/'
        else:
            entry['rootUri'] = urljoin(original.as_uri(), entry['rootUri'])
    packages = work / '.dart_tool/package_config.json'
    packages.parent.mkdir()
    packages.write_text(json.dumps(config))
    return app, packages


def main(args):
    if len(args) != 1 or args[0] not in ('analyze', 'cases', 'crash', 'limits'):
        raise SystemExit('offline only: analyze | cases | crash | limits')
    mode = args[0]
    local = ROOT / '.local'
    local.mkdir(exist_ok=True)
    if local.resolve() != local:
        raise ValueError('Invalid local directory')
    with tempfile.TemporaryDirectory(dir=local, prefix='h84-') as tmp:
        work = Path(tmp)
        app, packages = assemble(work)
        if mode == 'analyze':
            shutil.copyfile(ROOT / 'analysis_options.yaml', work / 'analysis_options.yaml')
            return subprocess.run(['dart', 'analyze', 'agent'], cwd=work).returncode
        script = app / TESTS / (mode + '.dart')
        if mode == 'crash':
            # One kernel build, independent OS processes for each fault.
            kernel = work / 'crash.dill'
            subprocess.run(['dart', 'compile', 'kernel', '--no-link-platform',
                            f'--packages={packages}', '-o', kernel, script],
                           cwd=work, stdout=sys.stderr, check=True)
            script = kernel
        return subprocess.run(['dart', '--disable-dart-dev', f'--packages={packages}', script],
                              cwd=ROOT, stdin=subprocess.DEVNULL).returncode


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
