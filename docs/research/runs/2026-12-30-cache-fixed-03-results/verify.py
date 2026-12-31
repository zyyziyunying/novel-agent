"""离线复算 03 的 11 笔用量和 1 笔握手失败。只读取脱敏记录与冻结清单。"""
import hashlib
import json
from pathlib import Path


def check(ok):
    if not ok:
        raise SystemExit('固定轨迹 03 记录不一致')


root = Path(__file__).resolve().parent
plan = json.loads((root.parent / '2026-12-30-cache-fixed-03/fixed.json').read_text('utf-8'))
r = json.loads((root / 'receipts.json').read_text('utf-8'))
wire = json.dumps(plan, sort_keys=True, ensure_ascii=False, separators=(',', ':')).encode()
check(hashlib.sha256(wire).hexdigest() == r['manifest'])
check(r['batch'] == plan['batch'] == 'openai-cache-sol-fixed-03')
check(not r['complete'] and r['stopped'] == 'handshake')
check(plan['order'] == list(r['arms']) == ['A', 'B', 'C'])
check(r['counts'] == r['generations'] == 12 <= min(plan['maxCounts'], plan['maxGenerations']))
check([len(a['calls']) for a in r['arms'].values()] == [5, 5, 2])
model = plan['models'][0]
rates = model['ratesTenthMicroUsd']
bill = held = elapsed = 0
for arm, group in r['arms'].items():
    calls = group['calls']
    for i, c in enumerate(calls, 1):
        check(c['index'] == i and c['countStatus'] == 'ok')
        check(c['countTrace']['phase'] == 'complete' and c['countTrace']['http'] == 200)
        elapsed += c['countMs'] + c['generateMs']
        t = c['generationTrace']
        if arm == 'C' and i == 2:
            check(c['counted'] == 1519 and c['generateMs'] == 5042)
            check(t['fault'] == c['status'] == 'handshake' and t['phase'] == 'opening')
            check(list(t['atMs']) == ['reserved', 'opening'])
            check(t['http'] is None and t['receivedBytes'] == 0)
            check(all(c[k] is None for k in ('mode', 'cacheVerdict', 'cacheEvidence', 'completion')))
            check(not {'input', 'read', 'write', 'output', 'microUsd', 'netTenthMicroUsd'}.intersection(c))
            check(c['heldMicroUsd'] == model['reserve'])
            held += c['heldMicroUsd']
            continue
        check(c['status'] == 'ok' and c['completion']['status'] == 'completed')
        check(t['phase'] == 'complete' and t['http'] == 200 and t['fault'] is None)
        check(0 <= c['read'] and 0 <= c['write'] and c['read'] + c['write'] <= c['input'])
        check(0 < c['input'] == c['counted'] <= plan['inputPerCall'])
        check(0 <= c['reasoning'] <= c['output'] <= plan['outputPerCall'])
        evidence = c['cacheEvidence']
        check(evidence['writeDetails'] == 'matched')
        if arm == 'C':
            check(c['mode'] == 'explicit' and c['cacheVerdict'] == 'confirmed')
            check(evidence['options'] == 'object' and evidence['ttl'] == '30m')
            check(evidence['mode'] == 'explicit' and evidence['prewarm'] == 'absent')
            check(evidence['comparison'] == 'absent')
        else:
            check(c['mode'] is None and c['cacheVerdict'] == 'requestDefault')
            check(evidence['options'] == 'absent')
        net = (c['read'] * (rates['input'] - rates['cached']) -
               c['write'] * (rates['cacheWrite'] - rates['input']))
        fee = (c['input'] * rates['input'] - net + c['output'] * rates['output'] + 9) // 10
        check(c['microUsd'] == fee and c['netTenthMicroUsd'] == net)
        bill += fee
    for segment, part in [('all', calls), ('initial', calls[:1]), ('followups', calls[1:])]:
        m = group['metrics'][segment]
        known = [c for c in part if c['status'] == 'ok']
        check(len(part) == m['calls'] and len(known) == m['metered'] == len(part) - m['failures'])
        for field in ('countMs', 'generateMs', 'heldMicroUsd'):
            check(m[field] == sum(c.get(field, 0) for c in part))
        check(sum(c['microUsd'] for c in known) == m['totalMicroUsd'])
        for key, field in [('input', 'input'), ('read', 'cacheRead'), ('write', 'cacheWrite'),
                           ('output', 'output'), ('reasoning', 'reasoning'),
                           ('netTenthMicroUsd', 'netSavingTenthMicroUsd')]:
            check(m[field] == (sum(c[key] for c in known) if known else None))
        if known:
            check(m['cachedRequests'] == sum(c['read'] > 0 for c in known))
            check(m['ordinary'] == m['input'] - m['cacheRead'] - m['cacheWrite'])
            check(m['inputTenthMicroUsd'] == m['input'] * rates['input'] - m['netSavingTenthMicroUsd'])
        else:
            check(m['cachedRequests'] is None and m['inputTenthMicroUsd'] is None)
        print(arm, segment, m['cacheRead'], '/', m['input'], m['totalMicroUsd'], 'known microUSD')
    duration = sum(c['countMs'] + c['generateMs'] for c in calls)
    check(group['wallMs'] is None if arm == 'C' else group['wallMs'] >= duration)
check([c['counted'] for c in r['arms']['B']['calls'][:2]] ==
      [c['counted'] for c in r['arms']['C']['calls']])
check(bill == r['knownMicroUsd'] == 58213 and held == r['heldMicroUsd'] == 30720)
check(bill + held <= plan['maxMicroUsd'] and elapsed == 57963)
print('PASS', bill, 'known microUSD', held, 'reserved microUSD', elapsed, 'request ms')
