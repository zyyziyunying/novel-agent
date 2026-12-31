"""Materialize the sealed H7 offline fixture with a narrowly scoped policy change.

01's private Dart parts name their owning library. Keep the originals immutable
and build the variant in a fresh private directory. Never load a live runner.
"""
from hashlib import sha256
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[2]
BASE = 'docs/research/runs/2026-12-31-h7-free-01'
OLD = 'openai-h7-free-01'
NEW = 'openai-h7-free-02'
DRIVER = 'agent/tool/h7_free_02.py'
TEST = 'agent/test/harness/h7/free_test.dart'
GUIDE = (
    'query 只填一个非空的连续字面词，按原样逐字匹配，最多 128 个 UTF-16 单元。'
    '优先用题中人名或短词，不要附加问题、检索指令、章号范围、引号或多个关键词。'
    '例如查找白鹭时传 {"query":"白鹭"}。未命中可换另一个短词或说明缺口，不重复同一查询。'
)
PINS = {
    f'{BASE}/free.json': '7287747ce97f279cae64612dba92f0e9d0f2d85ea0efbedf4fcf355f0ff65e7c',
    f'{BASE}-results/receipts.json': '3858e14d852ec0fa3159cf5efda0b8baf54af392c2d78d1a32cf369e49d05900',
    TEST: '2dd423caf2b94d0eff8db6b70eef42efad2f860a64557417c7d62976e310f198',
}


def checked(path, pin):
    data = (ROOT / path).read_bytes()
    if sha256(data).hexdigest() != pin:
        raise ValueError(f'Frozen input changed: {path}')
    return data


def sources():
    for path, pin in PINS.items():
        checked(path, pin)
    plan = json.loads(checked(f'{BASE}/free.json', PINS[f'{BASE}/free.json']))
    files = {}
    for path, pin in plan['sources'].items():
        data = checked(path, pin)
        if path in ('agent/tool/h7_free.dart', 'agent/tool/h7_free_host.dart',
                    'agent/tool/h7_free_mock.dart'):
            files[Path(path).name] = data
    entry = files['h7_free.dart'].decode()
    # Build the new task policy before projection, local sizing and fake counts.
    changes = {
        'autonomous-01': 'autonomous-02',
        BASE: BASE.replace('-01', '-02'),
        OLD: NEW,
        'novel-h7-free-01-': 'novel-h7-free-02-',
        "import 'h7_bounded.dart'": "import '../../agent/tool/h7_bounded.dart'",
        "import 'h7_retrieval_fixture.dart'": "import '../../agent/tool/h7_retrieval_fixture.dart'",
        'const _guardText =': f"const _guardText =\n    '{GUIDE}'",
        "'sources': {": f"""'predecessor': '{OLD}',
    'sources': {{
      '{DRIVER}': _file('{DRIVER}'),
      '{BASE}/free.json': _file('{BASE}/free.json'),
      '{BASE}-results/receipts.json': _file('{BASE}-results/receipts.json'),""",
    }
    for before, after in changes.items():
        if entry.count(before) != 1:
            raise ValueError('Unexpected offline template')
        entry = entry.replace(before, after)
    files['h7_free.dart'] = entry.encode()
    return files


def main(args):
    if len(args) != 1 or args[0] not in ('plan', 'mock', 'review', 'test'):
        raise SystemExit('offline only: plan | mock | review | test')
    local = ROOT / '.local'
    local.mkdir(exist_ok=True)
    if local.resolve() != local:
        raise SystemExit('Unexpected local directory')
    with TemporaryDirectory(dir=local, prefix='free02-') as tmp:
        work = Path(tmp)
        for name, data in sources().items():
            (work / name).write_bytes(data)
        if args[0] == 'test':
            # Run all of 01's negative cases against 02's manifest and policy.
            suite = checked(TEST, PINS[TEST]).decode().replace('../../../tool/h7_free.dart', 'h7_free.dart')
            (work / 'free_test.dart').write_text(suite)
            (work / 'guide_test.dart').write_text(
                "import 'h7_free.dart' as free;\n" +
                "import '../../agent/tool/h7_free_02_cases.dart' as cases;\n" +
                "void main() => cases.register(free.archive, free.rehearseFree, free.demonstration);\n")
            cmd = ['dart', 'test', str(work / 'free_test.dart'), str(work / 'guide_test.dart'),
                   '-j', '1', '-r', 'expanded']
        else:
            cmd = ['dart', '--packages=.dart_tool/package_config.json', str(work / 'h7_free.dart'), args[0]]
        return subprocess.run(cmd, cwd=ROOT, stdin=subprocess.DEVNULL).returncode


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
