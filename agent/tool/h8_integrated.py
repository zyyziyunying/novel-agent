"""H8-S3 offline acceptance. One candidate kernel, disposable synthetic sites only."""
from contextlib import ExitStack
import gzip
from hashlib import sha256
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import h8_creation
import h8_resume
from h8_creation import ROOT, AGENT

LOCAL = ROOT / '.local'
DATA = ROOT / 'docs/research/runs/2027-01-02-h8-s3'
TEST = AGENT / 'test/harness/h8/integrated'
S1 = DATA.parent / '2027-01-02-h8-s1'
S2 = DATA.parent / '2027-01-02-h8-s2'
BASE = {'s1': S1 / 'results.jsonl.gz', 'review': S1 / 'review.jsonl',
        'run': S2 / 'results.jsonl', 'supplement': S2 / 'supplement.jsonl'}
BATCHES = (*BASE, 'cross', 'story')


def checksum(path):
    return sha256(path.read_bytes()).hexdigest()


def inputs():
    files = [Path(__file__).resolve(), AGENT / 'tool/h8_resume.py', AGENT / 'tool/h8_creation.py',
             DATA / 'cases.json', S1 / 'cases.json', S1 / 'review.json', S2 / 'cases.json',
             S2 / 'supplement.json', DATA.parent / '2026-12-31-h83/cases.json',
             ROOT / 'pubspec.lock', ROOT / 'pubspec.yaml', AGENT / 'pubspec.yaml',
             ROOT / 'packages/novel_contracts/pubspec.yaml', *BASE.values(),
             *[AGENT / name for name in h8_creation.FIXTURES]]
    for folder in (AGENT / 'lib', ROOT / 'packages/novel_contracts/lib', h8_creation.SOURCE,
                   h8_resume.SOURCE, AGENT / h8_creation.TEST, AGENT / h8_resume.TEST, TEST):
        files.extend(p for p in folder.rglob('*') if p.name.endswith(('.dart', '.dart.in')))
    return {str(p.relative_to(ROOT)): checksum(p) for p in sorted(files)}


def reference(mode):
    raw = BASE[mode].read_bytes()
    return gzip.decompress(raw) if mode == 's1' else raw


def prepare(work, old=False):
    config, _ = (h8_creation if old else h8_resume).assemble(work)
    tests = work / 'agent' / h8_resume.TEST
    tests.mkdir(exist_ok=True)
    for name in (['paired'] if old else ['integrated', 'audit', 'story', 'paired']):
        shutil.copyfile(TEST / (name + '.dart.in'), tests / (name + '.dart'))
    if old:
        return config, tests / 'paired.dart'
    # Only extend the temporary test library with two parts. Never patch lib/.
    fixture = tests / 'cases.dart'
    text = fixture.read_text()
    for old_text, new_text in [
        ('show book, setBody, dispute;', 'show book, setBody, dispute, historical;'),
        ("part 'supplement.dart';", "part 'supplement.dart';\npart 'audit.dart';\npart 'story.dart';"),
    ]:
        if text.count(old_text) != 1:
            raise ValueError('fixture drift')
        text = text.replace(old_text, new_text)
    fixture.write_text(text)
    return config, tests / 'integrated.dart'


def build(work, old=False):
    config, script = prepare(work, old)
    out = work / 'offline.dill'
    subprocess.run(['dart', 'compile', 'kernel', '--no-link-platform', f'--packages={config}',
                    '-o', out, script], cwd=ROOT, check=True, stdin=subprocess.DEVNULL,
                   stdout=sys.stderr)
    files = {str(p.relative_to(work)): checksum(p) for p in sorted((work / 'agent').rglob('*.dart'))}
    return out, {'kernel': checksum(out), 'assembled': files}


def command(binary, identity):
    if checksum(binary) != identity['kernel']:
        raise ValueError('kernel changed during validation')
    return ['dart', '--disable-dart-dev', binary]


def paired(candidate, baseline, output):
    # No compilation, process launch, other benchmark or telemetry inside a timed interval.
    with ExitStack() as stack:
        workers = {}
        for version, cmd in [(10, baseline), (11, candidate + ['paired'])]:
            worker = stack.enter_context(subprocess.Popen(
                cmd, cwd=ROOT, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True))
            if worker.stdout.readline().strip() != 'READY':
                raise ValueError(f'warmup failed for {version}')
            workers[version] = worker
        for run in range(1, 7):
            for steps in [2, 40, 112]:
                for version in ([10, 11] if run % 2 else [11, 10]):
                    worker = workers[version]
                    print(steps, file=worker.stdin, flush=True)
                    row = json.loads(worker.stdout.readline())
                    if row['format'] != version or row['turns'] != steps:
                        raise ValueError('measurement order')
                    print(json.dumps({'round': run, **row}, ensure_ascii=False,
                                     separators=(',', ':')), file=output, flush=True)
                print('paired', run, steps, file=sys.stderr, flush=True)
        for worker in workers.values():
            worker.stdin.close()
            if worker.stdout.read() or worker.wait(timeout=60) != 0:
                raise ValueError('unclean worker shutdown')


def run(work, smoke):
    initial = inputs()
    binary, candidate = build(work)
    if smoke:
        subprocess.run([*command(binary, candidate), 'smoke3'], cwd=ROOT,
                       stdin=subprocess.DEVNULL, check=True)
        return
    dest = Path(tempfile.mkdtemp(dir=LOCAL, prefix='h8s3-run-'))
    print(dest.relative_to(ROOT), flush=True)
    sdk = subprocess.check_output(['dart', '--version'], text=True).strip()
    batches = {}
    for mode in BATCHES:
        path = dest / (mode + '.jsonl')
        with path.open('xb') as out:
            subprocess.run([*command(binary, candidate), mode], cwd=ROOT, check=True,
                           stdin=subprocess.DEVNULL, stdout=out)
        raw = path.read_bytes()
        if mode in BASE and raw != reference(mode):
            raise ValueError(f'candidate behavior drift in {mode}')
        batches[mode] = dict(kernel=checksum(binary), sha256=checksum(path), rows=len(raw.splitlines()))
        print('PASS', mode, batches[mode]['rows'], file=sys.stderr, flush=True)
    with tempfile.TemporaryDirectory(dir=LOCAL, prefix='h8s3-baseline-') as temp:
        prior, baseline = build(Path(temp), True)
        path = dest / 'paired.jsonl'
        with path.open('x') as stream:
            paired(command(binary, candidate), command(prior, baseline), stream)
        batches['paired'] = dict(kernel=checksum(binary), baseline=checksum(prior),
                                 sha256=checksum(path), rows=len(path.read_bytes().splitlines()))
    if inputs() != initial or any(b['kernel'] != candidate['kernel'] for b in batches.values()):
        raise ValueError('candidate identity drift')
    (dest / 'build.json').write_text(json.dumps(
        dict(sdk=sdk, inputs=initial, candidate=candidate, baseline=baseline, batches=batches),
        sort_keys=True, indent=2) + '\n')


def main(args):
    if len(args) != 1 or args[0] not in ['run', 'smoke', 'format', 'analyze']:
        raise SystemExit('offline only: run | smoke | format | analyze')
    LOCAL.mkdir(exist_ok=True)
    if LOCAL.resolve() != LOCAL:
        raise ValueError('unexpected temporary root')
    with tempfile.TemporaryDirectory(dir=LOCAL, prefix='h8s3-build-') as temp:
        work = Path(temp)
        if args[0] in ('run', 'smoke'):
            run(work, args[0] == 'smoke')
        else:
            _, script = prepare(work)
            if args[0] == 'format':
                files = [script.parent / src.stem for src in sorted(TEST.glob('*.dart.in'))]
                cmd = ['dart', 'format', '--output=none', '--set-exit-if-changed', *files]
            else:
                cmd = ['dart', 'analyze', '--fatal-infos', 'agent']
            subprocess.run(cmd, cwd=work, stdin=subprocess.DEVNULL, check=True)


if __name__ == '__main__':
    main(sys.argv[1:])
