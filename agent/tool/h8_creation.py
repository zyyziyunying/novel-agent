"""Isolated creation host. Only fixed synthetic tests, no library or provider options."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from urllib.parse import urljoin

ROOT = Path(__file__).resolve().parents[2]
AGENT = ROOT / 'agent'
SOURCE = AGENT / 'tool/h8_creation/src'
TEST = Path('test/harness/h8/creation')
FIXTURES = ('test/harness/h8/studio.dart', 'test/story_test.dart',
            'test/support/library_commands.dart', 'tool/h7_baseline.dart',
            'tool/h7_retrieval_fixture.dart', 'tool/h8_evidence.dart')


def assemble(work):
    app = work / 'agent'
    # Reuse unchanged parts of the same Dart library. One overlay, no patch chain.
    shutil.copytree(AGENT / 'lib', app / 'lib')
    for path in FIXTURES:
        (app / path).parent.mkdir(exist_ok=True, parents=True)
        shutil.copyfile(AGENT / path, app / path)
    mapped = []
    for source, dest in [(SOURCE, app / 'lib/src'), (AGENT / TEST, app / TEST)]:
        for template in sorted(source.rglob('*.dart.in')):
            dart = dest / template.relative_to(source).with_suffix('')
            dart.parent.mkdir(exist_ok=True, parents=True)
            shutil.copyfile(template, dart)
            mapped.append(dart)
    shutil.copyfile(ROOT / 'analysis_options.yaml', work / 'analysis_options.yaml')
    original = ROOT / '.dart_tool/package_config.json'
    config = json.loads(original.read_bytes())
    for entry in config['packages']:
        entry['rootUri'] = (app.as_uri() + '/' if entry['name'] == 'novel_agent'
                            else urljoin(original.as_uri(), entry['rootUri']))
    dest = work / '.dart_tool/package_config.json'
    dest.parent.mkdir()
    dest.write_text(json.dumps(config))
    return dest, mapped


def main(args):
    if len(args) != 1 or args[0] not in ('analyze', 'run', 'smoke', 'review', 'format'):
        raise SystemExit('offline only: analyze | run | smoke | review | format')
    mode = args[0]
    local = ROOT / '.local'
    local.mkdir(exist_ok=True)
    if local.resolve() != local:
        raise ValueError('unexpected temporary root')
    with tempfile.TemporaryDirectory(dir=local, prefix='creation-') as tmp:
        work = Path(tmp)
        config, files = assemble(work)
        if mode == 'analyze':
            subprocess.run(['dart', 'analyze', '--fatal-infos', 'agent'], cwd=work, check=True)
        elif mode == 'format':
            subprocess.run(['dart', 'format', '--output=none', '--set-exit-if-changed', *files],
                           cwd=work, check=True)
        else:
            script = work / 'agent' / TEST / 'cases.dart'
            if mode == 'run':
                output = work / 'creation.dill'
                subprocess.run(['dart', 'compile', 'kernel', '--no-link-platform',
                                f'--packages={config}', '-o', output, script],
                               cwd=work, check=True, stdout=sys.stderr)
                script = output
            subprocess.run(['dart', '--disable-dart-dev', f'--packages={config}', script, mode],
                           cwd=ROOT, check=True, stdin=subprocess.DEVNULL)


if __name__ == '__main__':
    main(sys.argv[1:])
