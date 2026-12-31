"""离线复算 02 已知生成与分段耗时。只读取脱敏文件及冻结清单。"""
import hashlib
import json
from pathlib import Path


def check(ok):
    if not ok:
        raise SystemExit('固定轨迹 02 记录不一致')


root = Path(__file__).resolve().parent
plan = json.loads((root.parent / '2026-12-30-cache-fixed-02/fixed.json').read_text('utf-8'))
r = json.loads((root / 'receipts.json').read_text('utf-8'))
wire = json.dumps(plan, sort_keys=True, ensure_ascii=False, separators=(',', ':')).encode()
check(hashlib.sha256(wire).hexdigest() == r['manifest'])
check(r['batch'] == plan['batch'] == 'openai-cache-sol-fixed-02')
check(not r['complete'] and r['stopped'] == 'cacheMode' and r['heldMicroUsd'] == 0)
check(r['generations'] == r['counts'] == 6)
check([len(r['arms'][k]['calls']) for k in plan['order']] == [5, 1, 0])
rates = plan['models'][0]['ratesTenthMicroUsd']
bill = elapsed = 0
for arm in plan['order']:
    group = r['arms'][arm]
    calls = group['calls']
    for i, c in enumerate(calls, 1):
        check(c['index'] == i and c['input'] == c['counted'] and c['countStatus'] == 'ok')
        check(c['completion']['status'] == 'completed')
        check(c['countTrace']['http'] == c['generationTrace']['http'] == 200)
        check(c['countTrace']['phase'] == 'complete')
        if arm == 'A':
            check(c['generationTrace']['phase'] == 'validatingCache')
            check(c['status'] == 'cacheMode' and c['mode'] is None)
        else:
            check(c['status'] == 'ok' and c['mode'] == 'explicit')
        gross = c['input'] * rates['input']
        net = (c['read'] * (rates['input'] - rates['cached']) -
               c['write'] * (rates['cacheWrite'] - rates['input']))
        fee = (gross - net + c['output'] * rates['output'] + 9) // 10
        check(c['microUsd'] == fee and c['netTenthMicroUsd'] == net)
        bill += fee
        elapsed += c['countMs'] + c['generateMs']
    for segment, part in [('all', calls), ('initial', calls[:1]), ('followups', calls[1:])]:
        m = group['metrics'][segment]
        if not part:
            check(m is None or m['calls'] == 0)
            continue
        check(len(part) == m['metered'] == m['calls'])
        for key, field in [('input', 'input'), ('read', 'cacheRead'), ('write', 'cacheWrite'),
                           ('output', 'output'), ('reasoning', 'reasoning'), ('microUsd', 'totalMicroUsd'),
                           ('netTenthMicroUsd', 'netSavingTenthMicroUsd'), ('countMs', 'countMs'),
                           ('generateMs', 'generateMs')]:
            check(sum(c[key] for c in part) == m[field])
        print(arm, segment, f"{m['cacheRead'] / m['input']:.2%}", m['totalMicroUsd'], 'microUSD')
check(bill == r['knownMicroUsd'] == 17847 and bill <= plan['maxMicroUsd'])
check(elapsed == 33097)
print('PASS', bill, 'microUSD', elapsed, 'request ms')
