"""Run the S1 single-draft workload against the tagged 0.2.0 sources."""
import json
from pathlib import Path
import subprocess
import tempfile

root = Path('.local/s8')
root.mkdir(parents=True, exist_ok=True)
with tempfile.TemporaryDirectory(dir=root) as staging:
    path = Path(staging)
    archive = subprocess.check_output([
        'git', 'archive', 'v0.2.0', 'agent/lib', 'agent/test/support/library_commands.dart',
        'packages/novel_contracts/lib',
    ])
    subprocess.run(['tar', '-xf', '-', '-C', staging], input=archive, check=True)
    config = Path('.dart_tool/package_config.json')
    packages = json.loads(config.read_text())
    # Resolve only the two product libraries from the tag. Reuse the SDK
    # workspace packages without downloading anything or switching branches.
    for item in packages['packages']:
        if item['name'] not in ('novel_agent', 'novel_contracts') and item['rootUri'].startswith('.'):
            item['rootUri'] = (config.parent / item['rootUri']).resolve().as_uri()
    (path / config.parent).mkdir()
    (path / config).write_text(json.dumps(packages))
    source = Path('agent/tool/s1_baseline.dart')
    code = source.read_text()
    code = code[:code.index('Future<void> fixture(')] + code[code.index('Future<void> main()'):]
    code = code.replace('  await fixture(false);\n  await fixture(true);\n', '')
    (path / source.parent).mkdir()
    (path / source).write_text(code)
    subprocess.run(['dart', '--packages=.dart_tool/package_config.json', str(source)], cwd=path, check=True)
