"""Build one isolated S2 library from complete source files. Synthetic data only."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from urllib.parse import urljoin

import h8_creation
from h8_creation import AGENT, ROOT, FIXTURES, SOURCE as COMMON, TEST as FIRST

SOURCE = AGENT / 'tool/h8_resume/src'
TEST = Path('test/harness/h8/resume')
CASES = ROOT / 'docs/research/runs/2027-01-02-h8-s2/cases.json'
RETIRED = {'checkpoint_journal.dart', 'checkpoint_session.dart', 'checkpoint_step.dart',
           'continuation.dart', 'reconciliation.dart', 'child_control.dart',
           'finalization.dart', 'replay_window.dart'}


def assemble(work):
    app = work / 'agent'
    def ignore(folder, names):
        return RETIRED if Path(folder) == AGENT / 'lib/src' else set()
    shutil.copytree(AGENT / 'lib', app / 'lib', ignore=ignore)
    for path in FIXTURES:
        (app / path).parent.mkdir(exist_ok=True, parents=True)
        shutil.copyfile(AGENT / path, app / path)
    mapped = {}
    for sources, dest in [((COMMON, SOURCE), app / 'lib/src'),
                          ((AGENT / FIRST, AGENT / TEST), app / TEST)]:
        selected = {f.relative_to(src).with_suffix(''): f
                    for src in sources for f in sorted(src.rglob('*.dart.in'))
                    if f.with_suffix('').name not in RETIRED}
        for rel, src in selected.items():
            dart = dest / rel
            dart.parent.mkdir(exist_ok=True, parents=True)
            shutil.copyfile(src, dart)
            mapped[src] = dart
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
    groups = json.loads(CASES.read_bytes())['groups']
    if len(args) != 1 or args[0] not in ('analyze', 'format', 'run', 'smoke', 's1', 'review', 'supplement', 'measure', *groups):
        raise SystemExit('offline only: analyze | format | run | smoke | s1 | review | registered group')
    mode = args[0]
    local = ROOT / '.local'
    local.mkdir(exist_ok=True)
    if local.resolve() != local:
        raise ValueError('unexpected temporary root')
    if mode == 'measure':
        for builder in (h8_creation.assemble, assemble):
            with tempfile.TemporaryDirectory(dir=local, prefix='measure-') as tmp:
                work = Path(tmp)
                config, _ = builder(work)
                script = work / 'agent' / TEST / 'measure.dart'
                script.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(AGENT / TEST / 'measure.dart.in', script)
                subprocess.run(['dart', '--disable-dart-dev', f'--packages={config}', script],
                               cwd=ROOT, check=True, stdin=subprocess.DEVNULL)
        return
    with tempfile.TemporaryDirectory(dir=local, prefix='resume-') as tmp:
        work = Path(tmp)
        config, files = assemble(work)
        if mode == 'analyze':
            subprocess.run(['dart', 'analyze', '--fatal-infos', 'agent'], cwd=work, check=True)
        elif mode == 'format':
            subprocess.run(['dart', 'format', '--output=none', '--set-exit-if-changed',
                            *files.values()], cwd=work, check=True)
        else:
            script = work / 'agent' / TEST / 'cases.dart'
            if mode in ('run', 's1', 'cuts', 'authorCuts', 'owner', 'smoke'):
                output = work / 'resume.dill'
                subprocess.run(['dart', 'compile', 'kernel', '--no-link-platform',
                                f'--packages={config}', '-o', output, script],
                               cwd=work, check=True, stdout=sys.stderr)
                script = output
            subprocess.run(['dart', '--disable-dart-dev', f'--packages={config}', script, mode],
                           cwd=ROOT, check=True, stdin=subprocess.DEVNULL)


if __name__ == '__main__':
    main(sys.argv[1:])
