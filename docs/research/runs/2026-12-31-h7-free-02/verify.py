"""Reconstruct 02 from the sealed 01 plan and wire archive, without running Dart."""
import hashlib
import json
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
BASE = HERE.parent / '2026-12-31-h7-free-01'
OLD = 'c313392c602778e9f61ee1d51f7635929e76fb98a35e9bf0f9c5c4f7bb99addf'
SEAL = 'f47cb59cd5a2c1727f68801a33f0c594899a1162e92e0f50c49bd3fadc605a0c'
GUIDE = (
    'query 只填一个非空的连续字面词，按原样逐字匹配，最多 128 个 UTF-16 单元。'
    '优先用题中人名或短词，不要附加问题、检索指令、章号范围、引号或多个关键词。'
    '例如查找白鹭时传 {"query":"白鹭"}。未命中可换另一个短词或说明缺口，不重复同一查询。'
)


def load(path):
    return json.loads(path.read_text('utf-8'))


def wire(obj, canonical=False):
    return json.dumps(obj, ensure_ascii=False, sort_keys=canonical, separators=(',', ':')).encode()


def sha(data):
    return hashlib.sha256(data).hexdigest()


def digest(obj):
    return sha(wire(obj, True))


def units(data):
    return len(data.decode().encode('utf-16-le')) // 2


def budget(p):
    assert p['authorized'] is False and p['mode'] == 'offline-preflight'
    assert p['ratesTenthsMicroUsd'] == dict(input=20, cached=1, cacheWrite=25, output=100)
    assert p['inputPerCall'] == 8192 and p['outputPerCall'] == 2048
    assert p['countMicroUsd'] == p['retries'] == 0
    worst = (8192 * 25 + 2048 * 100 + 9) // 10
    assert p['reserveMicroUsd'] == worst == 40960
    total = 0
    for t, cap in zip(p['tasks'], [4, 4, 4, 9]):
        assert cap == t['maxPairs'] == t['leader'] + t['readers'] * t['perReader']
        assert t['maxMicroUsd'] == cap * worst
        total += cap
    assert total == p['maxCounts'] == p['maxGenerations'] == 21
    assert total * worst == p['maxMicroUsd'] == 860160


def expected():
    p, m = load(BASE / 'free.json'), load(BASE / 'mock.json')
    assert digest(p) == m['manifest'] == OLD
    assert digest(m) == 'e368c99450aff269af815e7ff56a77b42a02360e2c8256cfe686cf093f02e79a'
    p['predecessor'] = p['batch']
    p['batch'] = m['batch'] = 'openai-h7-free-02'
    m['manifest'] = SEAL
    old_policy = p['retrieval']['policy']
    p['retrieval']['policy'] = GUIDE + old_policy
    for path in [ROOT / 'agent/tool/h7_free_02.py', BASE / 'free.json',
                 BASE.parent / '2026-12-31-h7-free-01-results/receipts.json']:
        p['sources'][str(path.relative_to(ROOT))] = sha(path.read_bytes())
    for path, pin in p['sources'].items():
        assert sha((ROOT / path).read_bytes()) == pin, path
    tasks = {t['id']: t for t in p['tasks']}
    for t in tasks.values():
        t['partitions'] = [s.replace('free-01-', 'free-02-') for s in t['partitions']]
    starts = []
    for row in m['pairs']:
        t = tasks[row['id']]
        body = row['mockCountBody']
        row['partition'] = f"novel-h7-free-02-{t['id']}-{row['run']}"
        assert row['partition'] in t['partitions']
        if t['id'] != 'T4':
            part, = body['input'][1]['content']
            head = json.loads(part['text'])
            assert head['task']['policy'] == old_policy
            head['task']['policy'] = GUIDE + old_policy
            part['text'] = wire(head, True).decode()
        gen = dict(body, store=False, service_tier='default', max_output_tokens=2048,
                   prompt_cache_options={'mode': 'explicit'}, prompt_cache_key=row['partition'])
        row['countSha256'] = sha(wire(body))
        row['generationSha256'] = sha(wire(gen))
        row['units'] = units(wire(gen))
        assert max(row['units'], units(wire(body))) <= p['localUtf16Limit']
        if row['step'] == 1 and row['run'] == 'lead':
            starts.append(t['id'])
            t['initial'] = {k: row[k] for k in t['initial']}
    assert starts == p['order'] == ['T1', 'T2', 'T3', 'T4']
    assert digest(p) == SEAL
    budget(p)
    assert m['counts'] == m['generations'] == len(m['pairs']) == 17
    assert m['complete'] and m['mock'] and m['networkRequests'] == m['actualMicroUsd'] == 0
    assert m['simulatedMicroUsd'] == sum(x['usage']['microUsd'] for x in m['pairs']) == 37400
    review = dict(mock=True, answers=[
        dict(task=t['id'], question=t['goal'], selection=t['selection'], scope=t['scope'], text=o['text'])
        for t, o in zip(p['tasks'], m['outcomes'])])
    return p, m, review


if __name__ == '__main__':
    if not __debug__ or sys.argv[1:] not in ([], ['--stdin']):
        raise SystemExit('python3 -B verify.py [--stdin] with assertions enabled')
    plan, mock, review = expected()
    assert digest(load(HERE / 'free.json')) == digest(plan)
    assert wire(load(HERE / 'mock.json')) == wire(mock)
    assert wire(load(HERE / 'review.json')) == wire(review)
    if len(sys.argv) == 2:
        fresh = json.load(sys.stdin)
        assert any(wire(fresh) == wire(load(HERE / f'{name}.json')) for name in ('free', 'mock', 'review'))
    print('PASS 4 heads, 17 mock pairs, max 21 pairs / 860160 micro-USD, real 0', SEAL)
