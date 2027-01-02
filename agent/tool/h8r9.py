"""Build the offline R9 author view on a disposable, verified R8 assembly."""
from hashlib import sha256
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import h8r8 as prior
from h8r8 import AGENT, LOCAL, ROOT, checksum, files, observe

BASE = json.loads((prior.DATA / 'build.json').read_bytes())
DATA = ROOT / 'docs/research/runs/2027-01-02-h8-r9'
PATCH = AGENT / 'tool/h8r9/citations.patch'
TEST = AGENT / 'test/harness/h8/r9/citations.dart.in'
VIEW = 'agent/lib/src/resume.dart'


def prepare(work):
    config, entry = prior.prepare(work)
    if prior.sources(work) != BASE['sources']:
        raise ValueError('R8 source drift')
    before = files(work)
    subprocess.run(['patch', '-s', '-f', '-F', '0', '-p1', '-i', PATCH],
                   cwd=(work / VIEW).parent, stdin=subprocess.DEVNULL, check=True)
    if files(work) != {**before, VIEW: checksum(work / VIEW)} or checksum(work / VIEW) == before[VIEW]:
        raise ValueError('unexpected runtime change')
    shutil.copyfile(TEST, entry.parent / 'citations.dart')
    cases = entry.parent / 'cases.dart'
    marker = "  if (args.single == 'r8')"
    text = cases.read_text().replace("part 'r8_query.dart';", "part 'r8_query.dart';\npart 'citations.dart';")
    cases.write_text(text.replace(marker, "  if (args.single == 'r9') return isolated(r9Citations);\n" + marker))
    return config, entry


def sources(work):
    return dict(assembled=sha256(json.dumps(files(work), sort_keys=True).encode()).hexdigest(),
                view=checksum(work / VIEW), patch=checksum(PATCH), driver=checksum(Path(__file__)))


def run(work, mode):
    config, entry = prepare(work)
    if mode == 'analyze':
        subprocess.run(['dart', 'analyze', '--fatal-infos', 'agent'], cwd=work, check=True)
        subprocess.run(['dart', 'format', '--output=none', '--set-exit-if-changed',
                        work / VIEW, entry.parent / 'citations.dart'], cwd=work, check=True)
        return
    binary = work / 'offline.dill'
    subprocess.run(['dart', 'compile', 'kernel', '--no-link-platform', f'--packages={config}',
                    '-o', binary, entry], cwd=ROOT, check=True, stdout=sys.stderr)
    build = dict(sources=sources(work), kernel=checksum(binary), batches={})
    if mode == 'smoke':
        sys.stdout.buffer.write(observe(binary, build, 'r9'))
        return
    out = Path(tempfile.mkdtemp(dir=LOCAL, prefix='h8r9-run-'))
    print(out.relative_to(ROOT), flush=True)
    for name in ('r9', *BASE['batches']):
        count = 3 if name in ('r9', 'r8', 'r7', 'r6', 'extra', 'r5') else 1
        rounds = [observe(binary, build, name) for _ in range(count)]
        raw = b''.join(rounds)
        (out / (name + '.jsonl')).write_bytes(raw)
        result = dict(kernel=build['kernel'], rows=len(raw.splitlines()), sha256=sha256(raw).hexdigest())
        if name == 'r9':
            if len(set(rounds)) != 1 or result['rows'] != 24:
                raise ValueError('R9 rounds differ')
        elif result != dict(BASE['batches'][name], kernel=build['kernel']):
            raise ValueError('R8 regression: ' + name)
        build['batches'][name] = result
        print('recorded', name, result['rows'], file=sys.stderr, flush=True)
    if sources(work) != build['sources'] or checksum(binary) != build['kernel']:
        raise ValueError('candidate changed')
    (out / 'build.json').write_text(json.dumps(build, sort_keys=True, indent=2) + '\n')


if __name__ == '__main__':
    if sys.argv[1:] not in (['smoke'], ['run'], ['analyze']):
        raise SystemExit('offline only: smoke | run | analyze')
    LOCAL.mkdir(exist_ok=True)
    if LOCAL.resolve() != LOCAL:
        raise ValueError('unexpected temporary root')
    with tempfile.TemporaryDirectory(dir=LOCAL, prefix='h8r9-build-') as tmp:
        run(Path(tmp), sys.argv[1])
