"""Run the three R7 checks and the frozen R6 batches in one offline build."""
from hashlib import sha256
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import h8r6 as prior
from h8r6 import AGENT, LOCAL, ROOT, checksum
from h8r5 import files, observe

PATCH = AGENT / 'tool/h8r7/repairs.patch'
TEST = AGENT / 'test/harness/h8/r7'
DATA = ROOT / 'docs/research/runs/2027-01-02-h8-r7'
CHANGES = ['agent/lib/src/' + x + '.dart' for x in ('author_materials', 'evidence', 'steps')]
BASE = json.loads((prior.DATA / 'build.json').read_bytes())


def prepare(work):
    config, entry = prior.prepare(work)
    if prior.sources(work) != BASE['sources']:
        raise ValueError('R6 source drift')
    subprocess.run(['patch', '-s', '-f', '-F', '0', '-p1', '-i', PATCH],
                   cwd=work / 'agent/lib/src', stdin=subprocess.DEVNULL, check=True)
    cases = entry.parent / 'cases.dart'
    text = cases.read_text()
    for name in ('memory', 'usage', 'selection'):
        shutil.copyfile(TEST / f'{name}.dart.in', cases.parent / f'r7_{name}.dart')
        text = text.replace("part 'ended.dart';", f"part 'ended.dart';\npart 'r7_{name}.dart';")
    marker = "  if (args.single == 'r6')"
    if text.count(marker) != 1:
        raise ValueError('unexpected R6 entry')
    cases.write_text(text.replace(marker, """  if (args.single == 'r7') {
    return isolated(() async {
      for (final test in [r7Memory, r7Usage, r7Selection]) {
        stdout.writeln(jsonEncode(await test()));
      }
    });
  }
""" + marker))
    return config, entry


def sources(work):
    assembled = sha256(json.dumps(files(work), sort_keys=True).encode()).hexdigest()
    return dict(assembled=assembled, patch=checksum(PATCH), driver=checksum(Path(__file__)),
                runtime={p: checksum(work / p) for p in CHANGES})


def run(work, mode):
    config, entry = prepare(work)
    if mode == 'analyze':
        subprocess.run(['dart', 'analyze', '--fatal-infos', 'agent'], cwd=work, check=True)
        subprocess.run(['dart', 'format', '--output=none', '--set-exit-if-changed',
                        *(work / p for p in CHANGES), *entry.parent.glob('r7_*.dart')], cwd=work, check=True)
        return
    binary = work / 'offline.dill'
    info = {'sources': sources(work), 'batches': {}}
    subprocess.run(['dart', 'compile', 'kernel', '--no-link-platform', f'--packages={config}',
                    '-o', binary, entry], cwd=ROOT, check=True, stdout=sys.stderr)
    info['kernel'] = checksum(binary)
    first = observe(binary, info, 'r7')
    if mode == 'smoke':
        sys.stdout.buffer.write(first)
        return
    out = Path(tempfile.mkdtemp(dir=LOCAL, prefix='h8r7-run-'))
    print(out.relative_to(ROOT), flush=True)
    for name in ('r7', *prior.BATCHES):
        rounds = 3 if name in ('r7', 'r6', 'extra', 'r5') else 1
        raw = b''.join(first if name == 'r7' and i == 0 else observe(binary, info, name)
                       for i in range(rounds))
        (out / (name + '.jsonl')).write_bytes(raw)
        summary = dict(rows=len(raw.splitlines()), sha256=sha256(raw).hexdigest())
        if name == 'r7':
            if raw != first * 3 or summary['rows'] != 9:
                raise ValueError('R7 rounds differ')
        elif dict(summary, kernel=BASE['kernel']) != BASE['batches'][name]:
            raise ValueError('R6 regression: ' + name)
        info['batches'][name] = dict(summary, kernel=info['kernel'])
        print('recorded', name, summary['rows'], file=sys.stderr, flush=True)
    if sources(work) != info['sources'] or checksum(binary) != info['kernel']:
        raise ValueError('candidate changed')
    (out / 'build.json').write_text(json.dumps(info, sort_keys=True, indent=2) + '\n')


if __name__ == '__main__':
    if sys.argv[1:] not in (['smoke'], ['run'], ['analyze']):
        raise SystemExit('offline only: smoke | run | analyze')
    LOCAL.mkdir(exist_ok=True)
    if LOCAL.resolve() != LOCAL:
        raise ValueError('unexpected temporary root')
    with tempfile.TemporaryDirectory(dir=LOCAL, prefix='h8r7-build-') as tmp:
        run(Path(tmp), sys.argv[1])
