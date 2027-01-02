"""Offline R5. Apply one change set in a disposable copy of the sealed S3 host."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import h8_integrated as s3
from h8_integrated import ROOT, AGENT, LOCAL, checksum, command

PATCH = AGENT / 'tool/h8r5/repairs.patch'
TEST = AGENT / 'test/harness/h8/r5'
DATA = ROOT / 'docs/research/runs/2027-01-02-h8-r5'
CHANGED = {'agent/lib/src/' + n + '.dart' for n in ('author_run', 'evidence', 'resume', 'story_nodes')}


def inputs():
    return {**s3.inputs(), **{str(p.relative_to(ROOT)): checksum(p)
            for p in [Path(__file__).resolve(), PATCH, *sorted(TEST.glob('*.dart.in'))]}}


def files(work):
    return {str(p.relative_to(work)): checksum(p) for p in (work / 'agent').rglob('*.dart')}


def prepare(work, before=False):
    config, entry = s3.prepare(work)
    frozen = json.loads((s3.DATA / 'build.json').read_bytes())
    if files(work) != frozen['candidate']['assembled'] or s3.inputs() != frozen['inputs']:
        raise ValueError('S3 baseline changed')
    if not before:
        subprocess.run(['patch', '-s', '-f', '-F', '0', '-p1', '-i', PATCH],
                       cwd=work / 'agent/lib/src', stdin=subprocess.DEVNULL, check=True)
        if {k for k, v in files(work).items() if frozen['candidate']['assembled'].get(k) != v} != CHANGED:
            raise ValueError('unexpected runtime change')

    def replace(name, old, new):
        path = entry.parent / name
        text = path.read_text()
        if text.count(old) != 1:
            raise ValueError(name)
        path.write_text(text.replace(old, new))

    parts = []
    for src in sorted(TEST.glob('*.dart.in')):
        shutil.copyfile(src, entry.parent / src.stem)
        parts.append(f"part '{src.stem}';")
    replace('cases.dart', "part 'story.dart';", "part 'story.dart';\n" + '\n'.join(parts))
    replace('cases.dart', "  if (args.single == 'supplement')", """  if (args.single == 'extra') return isolated(runExtra);
  if (args.single == 'r5') {
    return isolated(() async {
      for (final test in [r5Ids, r5History, r5Cancel]) {
        stdout.writeln(jsonEncode(await test()));
      }
    });
  }
  if (args.single == 'supplement')""")
    replace('faults.dart', '    await db.stepCheckpoint(',
            "    File('original-token').writeAsStringSync(token(), flush: true);\n    await db.stepCheckpoint(")
    return config, entry


def build(work, before):
    config, entry = prepare(work, before)
    out = work / 'offline.dill'
    subprocess.run(['dart', 'compile', 'kernel', '--no-link-platform', f'--packages={config}',
                    '-o', out, entry], cwd=ROOT, check=True, stdin=subprocess.DEVNULL,
                   stdout=sys.stderr)
    return out, {'kernel': checksum(out), 'assembled': files(work)}


def observe(binary, info, mode):
    return subprocess.check_output([*command(binary, info), mode], cwd=ROOT,
                                   stdin=subprocess.DEVNULL)


def run(work):
    initial = inputs()
    dest = Path(tempfile.mkdtemp(dir=LOCAL, prefix='h8r5-run-'))
    print(dest.relative_to(ROOT), flush=True)
    with tempfile.TemporaryDirectory(dir=LOCAL, prefix='h8r5-before-') as tmp:
        old, before = build(Path(tmp), True)
        original = observe(old, before, 'extra')
        if original != (DATA / 'before.jsonl').read_bytes():
            raise ValueError('original review no longer reproduced')
        before['observations'] = checksum(DATA / 'before.jsonl')
    binary, info = build(work, False)
    batches = {}
    for mode in ('extra', 'r5', *s3.BATCHES):
        path = dest / (mode + '.jsonl')
        rounds = 3 if mode in ('extra', 'r5') else 1
        with path.open('xb') as output:
            for _ in range(rounds):
                output.write(observe(binary, info, mode))
        raw = path.read_bytes()
        if mode in s3.BASE and raw != s3.reference(mode):
            raise ValueError('prior behavior changed: ' + mode)
        batches[mode] = dict(kernel=info['kernel'], sha256=checksum(path), rows=len(raw.splitlines()))
        print('recorded', mode, batches[mode]['rows'], file=sys.stderr, flush=True)
    with tempfile.TemporaryDirectory(dir=LOCAL, prefix='h8r5-pair-') as tmp:
        other, baseline = s3.build(Path(tmp), True)
        path = dest / 'paired.jsonl'
        with path.open('x') as stream:
            s3.paired(command(binary, info), command(other, baseline), stream)
        batches['paired'] = dict(kernel=checksum(binary), baseline=checksum(other),
                                 sha256=checksum(path), rows=len(path.read_bytes().splitlines()))
    if inputs() != initial or checksum(binary) != info['kernel']:
        raise ValueError('candidate drift')
    (dest / 'build.json').write_text(json.dumps(dict(inputs=initial, candidate=info, before=before,
        baseline=baseline, batches=batches), indent=2, sort_keys=True) + '\n')


def main(args):
    if len(args) != 1 or args[0] not in ('run', 'smoke', 'analyze', 'format'):
        raise SystemExit('offline only: run | smoke | analyze | format')
    LOCAL.mkdir(exist_ok=True)
    if LOCAL.resolve() != LOCAL:
        raise ValueError('temporary root')
    with tempfile.TemporaryDirectory(dir=LOCAL, prefix='h8r5-build-') as tmp:
        work = Path(tmp)
        if args == ['run']:
            run(work)
        elif args == ['smoke']:
            binary, info = build(work, False)
            for mode in ('extra', 'r5'):
                sys.stdout.buffer.write(observe(binary, info, mode))
        else:
            _, entry = prepare(work)
            paths = [work / p for p in sorted(CHANGED)] + [entry.parent / p.stem for p in TEST.glob('*.dart.in')]
            cmd = (['dart', 'format', '--set-exit-if-changed', '--output=none', *paths]
                   if args == ['format'] else ['dart', 'analyze', '--fatal-infos', 'agent'])
            subprocess.run(cmd, cwd=work, check=True, stdin=subprocess.DEVNULL)


if __name__ == '__main__':
    main(sys.argv[1:])
