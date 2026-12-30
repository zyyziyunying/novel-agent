"""只核对已解盲的 L1 双初读 V2 汇总。从标准输入读取，无需原始账本。"""
import json
from pathlib import Path
import sys


def check(ok, location):
    if not ok:
        raise SystemExit(f"不一致：{location}")


def compare(expected, current, location):
    check(type(current) is type(expected), location)
    if not isinstance(expected, dict):
        check(current == expected, location)
        return
    extra = set()
    if 'calls' in expected:
        extra = {'metered', 'failures', 'heldMicroUsd'}
        check(current.get('metered') == expected['calls'], location)
        check(current.get('failures') == current.get('heldMicroUsd') == 0, location)
    check(set(current) == set(expected) | extra, location)
    for field, value in expected.items():
        compare(value, current[field], location + '.' + field)


def main():
    path = (Path(__file__).resolve().parent.parent /
            '2026-12-30-openai-l1-pair-v2-results' / 'baseline.json')
    baseline = json.loads(path.read_text(encoding='utf-8'))
    current = json.load(sys.stdin)
    check(current.get('mock') is False, 'mock')
    fields = {'batch', 'manifest', 'model', 'template', 'outputCap', 'complete',
              'counts', 'generations', 'knownMicroUsd', 'heldMicroUsd', 'groups'}
    check(set(current) == fields | {'mock'}, 'fields')
    for key in fields:
        compare(baseline[key], current[key], key)
    print('V2 批号、清单、模型、模板、输出上限、各组与各会话分轮汇总一致')


if __name__ == '__main__':
    main()
