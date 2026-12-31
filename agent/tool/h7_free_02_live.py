"""Build and test the one-shot H7 free-02 runner. Never dispatch from Python."""
from hashlib import sha256
import json
from pathlib import Path
import subprocess
import sys

import h7_free_02 as frozen

ROOT = frozen.ROOT
SEAL = 'f47cb59cd5a2c1727f68801a33f0c594899a1162e92e0f50c49bd3fadc605a0c'
PREVIOUS = 'c313392c602778e9f61ee1d51f7635929e76fb98a35e9bf0f9c5c4f7bb99addf'
DIR = '.local/h7-free-02-runner'
RUNNER = 'h7_free_live.dart'
TEST = 'free_live_test.dart'


def build():
    plan = json.loads((ROOT / frozen.BASE.replace('free-01', 'free-02') / 'free.json').read_bytes())
    if sha256(json.dumps(plan, ensure_ascii=False, sort_keys=True,
                         separators=(',', ':')).encode()).hexdigest() != SEAL:
        raise ValueError('Manifest mismatch')
    for path, pin in plan['sources'].items():
        frozen.checked(path, pin)
    files = frozen.sources()
    if sha256(files['h7_free.dart']).hexdigest() != 'd5de7ea15410737a314374e1110669acdc0000e9bcdb33dadc19256e4f1ec598':
        raise ValueError('Offline runner mismatch')
    runner = frozen.checked('agent/tool/' + RUNNER,
                            '9cea29cae01a3d1ad921d71b29a7444c17cfc0876aa5c5021c84205e1e5a2b13').decode()
    tests = frozen.checked('agent/test/harness/h7/' + TEST,
                           'd2d3f84f01969f4740fdc2eb0b3fdaa47a6cc2f0485e87f02e8c4965eebf06b4').decode()
    # Same HTTP transport, validation, time limits, durable accounting and host.
    # Bind the materialized Dart parts to their own hashes before each request.
    pins = '\n'.join(f"        _file('{DIR}/{name}') == '{sha256(data).hexdigest()}' &&"
                     for name, data in files.items())
    changes = {
        PREVIOUS: SEAL,
        frozen.OLD: frozen.NEW,
        'novel-h7-free-01-': 'novel-h7-free-02-',
        'agent/tool/' + RUNNER: DIR + '/' + RUNNER,
        "import 'h7_bounded.dart'": "import '../../agent/tool/h7_bounded.dart'",
        "import 'h7_retrieval_fixture.dart'": "import '../../agent/tool/h7_retrieval_fixture.dart'",
        'const _guardText =': f"const _guardText =\n    '{frozen.GUIDE}'",
        '    digest(_plan) == manifest &&': '    digest(_plan) == manifest &&\n' + pins,
    }
    for before, after in changes.items():
        if runner.count(before) != 1:
            raise ValueError('Unexpected transport template')
        runner = runner.replace(before, after)
    files[RUNNER] = runner.encode()
    tests = tests.replace('../../../tool/', '').replace(frozen.OLD, frozen.NEW)
    tests = tests.replace('agent/tool/' + RUNNER, DIR + '/' + RUNNER)
    # The historical seven-decision regression always uses the stopped 01 data.
    tests = tests.replace('${offline.archive}-results/', frozen.BASE + '-results/')
    files[TEST] = tests.encode()
    return files


def main(args):
    if len(args) != 1 or args[0] not in ('prepare', 'test', 'inspect', 'review'):
        raise SystemExit('prepare | test | inspect | review')
    work = ROOT / DIR
    if work.resolve() != work:
        raise SystemExit('Unexpected directory')
    files = build()
    if args[0] == 'prepare':
        work.mkdir(mode=0o700, parents=True, exist_ok=True)
        for name, data in files.items():
            path = work / name
            if not path.exists():
                with path.open('xb') as out:
                    out.write(data)
    for name, data in files.items():
        path = work / name
        if path.is_symlink() or path.read_bytes() != data:
            raise SystemExit('Unexpected runner bytes')
    if args[0] == 'prepare':
        print(sha256(files[RUNNER]).hexdigest())
        return 0
    if args[0] == 'test':
        cmd = ['dart', 'test', str(work / TEST), '-j', '1', '-r', 'expanded']
    else:
        cmd = ['dart', '--packages=.dart_tool/package_config.json', str(work / RUNNER), args[0]]
    return subprocess.run(cmd, cwd=ROOT, stdin=subprocess.DEVNULL).returncode


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
