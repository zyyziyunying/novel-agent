"""H8-R6: exercise the approved R5 host with a small, isolated change set."""
import gzip
from hashlib import sha256
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import h8r5 as prior
from h8r5 import ROOT, AGENT, LOCAL, checksum

PATCH = AGENT / 'tool/h8r6/finish.patch'
TEST = AGENT / 'test/harness/h8/r6'
DATA = ROOT / 'docs/research/runs/2027-01-02-h8-r6'
FILES = ('author_run', 'resume', 'sqlite_changes', 'steps', 'story_plans')
BATCHES = ('r6', 'story', 'cross', 'extra', 'r5', *prior.s3.BASE)


def sources(work):
    files = prior.files(work)
    base = json.loads((prior.DATA / 'build.json').read_bytes())['candidate']['assembled']
    runtime = {p for p in files.keys() | base.keys() if p.startswith('agent/lib/')}
    changes = {p: files[p] for p in runtime if files.get(p) != base.get(p)}
    if changes.keys() != {'agent/lib/src/' + f + '.dart' for f in FILES}:
        raise ValueError('unexpected runtime change')
    return dict(assembled=sha256(json.dumps(files, sort_keys=True).encode()).hexdigest(),
                changed=changes, patch=checksum(PATCH), driver=checksum(Path(__file__)))


def prepare(work):
    config, entry = prior.prepare(work)
    base = json.loads((prior.DATA / 'build.json').read_bytes())
    if prior.files(work) != base['candidate']['assembled'] or prior.inputs() != base['inputs']:
        raise ValueError('R5 source drift')
    src = work / 'agent/lib/src'
    subprocess.run(['patch', '-s', '-f', '-F', '0', '-p1', '-i', PATCH],
                   cwd=src, stdin=subprocess.DEVNULL, check=True)
    tests = entry.parent
    for file in TEST.glob('*.dart.in'):
        shutil.copyfile(file, tests / file.stem)

    def replace(name, marker, text):
        path = tests / name
        value = path.read_text()
        if value.count(marker) != 1:
            raise ValueError(marker)
        path.write_text(value.replace(marker, text))

    replace('cases.dart', "part 'story.dart';", "part 'story.dart';\npart 'writes.dart';\npart 'ended.dart';")
    replace('cases.dart', "  if (args.single == 'extra')", """  if (args.single == 'r6') {
    return isolated(() async {
      stdout.writeln(jsonEncode({...await r6Writes(), ...await r6Ended()}));
    });
  }
  if (args.single == 'extra')""")
    replace('faults.dart', "            'prepare' => committed",
            "            'stop' when committed => 'terminated',\n            'prepare' => committed")
    return config, entry


def reference(name):
    if name in ('extra', 'r5'):
        return (prior.DATA / (name + '.jsonl')).read_bytes()
    if name in ('cross', 'story'):
        return gzip.decompress((prior.s3.DATA / (name + '.jsonl.gz')).read_bytes())
    raw = prior.s3.reference(name)
    if name not in ('run', 'review'):
        return raw
    # A retired session is distinct from the billing state of its last call.
    rows = [json.loads(line) for line in raw.splitlines()]
    for item in rows:
        if item['id'] == 'interleave':
            for row in item['rows']:
                row['old'] = 'terminated'
        if item['id'] == 'scale':
            for row in item['rows']:
                row['traceRemoved'] = 0
        if item['id'] == 'cuts':
            for row in item['rows']:
                if row['op'] == 'stop' and row['edge'] == 'after':
                    row['phase'] = 'terminated'
    return b''.join((json.dumps(row, ensure_ascii=False, separators=(',', ':')) + '\n').encode()
                    for row in rows)


def run(work, mode):
    config, entry = prepare(work)
    inputs = sources(work)
    changed = [work / 'agent/lib/src' / (name + '.dart') for name in FILES]
    if mode == 'analyze':
        subprocess.run(['dart', 'analyze', '--fatal-infos', 'agent'], cwd=work, check=True)
        subprocess.run(['dart', 'format', '--output=none', '--set-exit-if-changed', *changed,
                        *(entry.parent / f.stem for f in TEST.glob('*.dart.in'))], cwd=work, check=True)
        return
    binary = work / 'r6.dill'
    subprocess.run(['dart', 'compile', 'kernel', '--no-link-platform', f'--packages={config}',
                    '-o', binary, entry], cwd=ROOT, check=True, stdout=sys.stderr)
    info = {'kernel': checksum(binary)}
    if mode == 'smoke':
        sys.stdout.buffer.write(prior.observe(binary, info, 'r6'))
        return
    dest = Path(tempfile.mkdtemp(dir=LOCAL, prefix='h8r6-run-'))
    print(dest.relative_to(ROOT), flush=True)
    batches = {}
    for name in BATCHES:
        count = 3 if name in ('r6', 'extra', 'r5') else 1
        raw = b''.join(prior.observe(binary, info, name) for _ in range(count))
        (dest / (name + '.jsonl')).write_bytes(raw)
        if name != 'r6' and raw != reference(name):
            raise ValueError('changed behavior: ' + name)
        lines = raw.splitlines()
        if name == 'r6' and (len(lines) != 3 or len(set(lines)) != 1):
            raise ValueError('R6 rounds differ')
        batches[name] = dict(kernel=info['kernel'], sha256=sha256(raw).hexdigest(), rows=len(lines))
        print('recorded', name, len(lines), file=sys.stderr, flush=True)
    if sources(work) != inputs or checksum(binary) != info['kernel']:
        raise ValueError('candidate changed during run')
    (dest / 'build.json').write_text(json.dumps(dict(**info, sources=inputs, batches=batches),
                                                indent=2, sort_keys=True) + '\n')


if __name__ == '__main__':
    if sys.argv[1:] not in (['smoke'], ['run'], ['analyze']):
        raise SystemExit('offline only: smoke | run | analyze')
    LOCAL.mkdir(exist_ok=True)
    if LOCAL.resolve() != LOCAL:
        raise ValueError('unexpected temporary root')
    with tempfile.TemporaryDirectory(dir=LOCAL, prefix='h8r6-build-') as tmp:
        run(Path(tmp), sys.argv[1])
