"""Exercise the R8 query change in a disposable copy of the frozen R7 host."""
from hashlib import sha256
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import h8r7 as prior
from h8r7 import ROOT, LOCAL, AGENT, files, checksum, observe

PATCH = AGENT / 'tool/h8r8/query.patch'
TEST = AGENT / 'test/harness/h8/r8/query.dart.in'
DATA = ROOT / 'docs/research/runs/2027-01-02-h8-r8'
BASE = json.loads((prior.DATA / 'build.json').read_bytes())
STEPS = 'agent/lib/src/steps.dart'


def prepare(work):
    config, entry = prior.prepare(work)
    if prior.sources(work) != BASE['sources']:
        raise ValueError('R7 source drift')
    before = files(work)
    subprocess.run(['patch', '-s', '-f', '-F', '0', '-p1', '-i', PATCH],
                   cwd=(work / STEPS).parent, stdin=subprocess.DEVNULL, check=True)
    if files(work) != {**before, STEPS: checksum(work / STEPS)} or checksum(work / STEPS) == before[STEPS]:
        raise ValueError('unexpected runtime change')
    shutil.copyfile(TEST, entry.parent / 'r8_query.dart')
    cases = entry.parent / 'cases.dart'
    text = cases.read_text()
    marker = "  if (args.single == 'r7')"
    if text.count(marker) != 1 or text.count("part 'ended.dart';") != 1:
        raise ValueError('unexpected R7 entry')
    text = text.replace("part 'ended.dart';", "part 'ended.dart';\npart 'r8_query.dart';")
    cases.write_text(text.replace(marker, """  if (args.single == 'r8') {
    return isolated(() async {
      for (final timing in ['before', 'during', 'after', 'clear']) {
        for (final term in ['陈默', '雨天']) {
          stdout.writeln(jsonEncode(await r8Query(timing, term)));
        }
      }
    });
  }
""" + marker))
    return config, entry


def sources(work):
    return dict(assembled=sha256(json.dumps(files(work), sort_keys=True).encode()).hexdigest(),
                steps=checksum(work / STEPS), patch=checksum(PATCH), driver=checksum(Path(__file__)))


def run(work, mode):
    config, entry = prepare(work)
    if mode == 'analyze':
        subprocess.run(['dart', 'analyze', '--fatal-infos', 'agent'], cwd=work, check=True)
        subprocess.run(['dart', 'format', '--output=none', '--set-exit-if-changed',
                        work / STEPS, entry.parent / 'r8_query.dart'], cwd=work, check=True)
        return
    build = dict(sources=sources(work), batches={})
    binary = work / 'offline.dill'
    subprocess.run(['dart', 'compile', 'kernel', '--no-link-platform', f'--packages={config}',
                    '-o', binary, entry], cwd=ROOT, check=True, stdout=sys.stderr)
    build['kernel'] = checksum(binary)
    if mode == 'smoke':
        sys.stdout.buffer.write(observe(binary, build, 'r8'))
        return
    out = Path(tempfile.mkdtemp(dir=LOCAL, prefix='h8r8-run-'))
    print(out.relative_to(ROOT), flush=True)
    for name in ('r8', *BASE['batches']):
        count = 3 if name in ('r8', 'r7', 'r6', 'extra', 'r5') else 1
        rounds = [observe(binary, build, name) for _ in range(count)]
        raw = b''.join(rounds)
        (out / (name + '.jsonl')).write_bytes(raw)
        result = dict(kernel=build['kernel'], rows=len(raw.splitlines()), sha256=sha256(raw).hexdigest())
        if name == 'r8':
            if len(set(rounds)) != 1 or result['rows'] != 24:
                raise ValueError('R8 rounds differ')
        elif result != dict(BASE['batches'][name], kernel=build['kernel']):
            raise ValueError('R7 regression: ' + name)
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
    with tempfile.TemporaryDirectory(dir=LOCAL, prefix='h8r8-build-') as tmp:
        run(Path(tmp), sys.argv[1])
