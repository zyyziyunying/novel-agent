"""只读复算 C 固定轨迹 04 的脱敏记录和连接连续性。"""
from collections import Counter
import hashlib
import json
from pathlib import Path


def check(ok):
    if not ok:
        raise SystemExit('固定轨迹 04 复核不一致')


root = Path(__file__).resolve().parent
plan = json.loads((root.parent / '2026-12-30-cache-fixed-04/fixed.json').read_text('utf-8'))
r = json.loads((root / 'receipts.json').read_text('utf-8'))
wire = json.dumps(plan, sort_keys=True, ensure_ascii=False, separators=(',', ':')).encode()
check(hashlib.sha256(wire).hexdigest() == r['manifest'])
check(r['batch'] == plan['batch'] == 'openai-cache-sol-fixed-04')
check(plan['order'] == list(r['arms']) == ['C'] and plan['retries'] == 0)
check(r['counts'] <= plan['maxCounts'] == 5 and r['generations'] <= plan['maxGenerations'] == 5)
g = r['arms']['C']
calls = g['calls']
check(r['counts'] == len(calls) and r['generations'] == sum('generationTrace' in c for c in calls))
rates = plan['models'][0]['ratesTenthMicroUsd']
traces = []
for i, c in enumerate(calls, 1):
    check(i == c['index'])
    for field in ('countTrace', 'generationTrace'):
        if field not in c:
            continue
        t = c[field]
        marks = t['atMs']
        check(marks['reserved'] == 0 and list(marks.values()) == sorted(marks.values()))
        check(t['phase'] == list(marks)[-1])
        if t['phase'] == 'complete':
            check(t['fault'] is None and t['http'] == 200 and t['receivedBytes'] > 0)
            check(t['link'] in ('first', 'changed', 'same', 'unknown'))
            check(isinstance(t['peerPersistent'], bool))
        if t['link'] == 'same':
            check(bool(traces) and traces[-1]['peerPersistent'] is True)
        if t['link'] == 'first':
            check(not traces)
        traces.append(t)
    if 'input' not in c:
        continue
    check(0 < c['counted'] == c['input'] <= plan['inputPerCall'])
    check(0 <= c['reasoning'] <= c['output'] <= plan['outputPerCall'])
    check(0 <= c['read'] and 0 <= c['write'] and c['read'] + c['write'] <= c['input'])
    if c['status'] == 'ok':
        check(c['mode'] == 'explicit' and c['cacheVerdict'] == 'confirmed')
        check(c['cacheEvidence']['ttl'] == '30m' and c['completion']['status'] == 'completed')
    net = (c['read'] * (rates['input'] - rates['cached']) -
           c['write'] * (rates['cacheWrite'] - rates['input']))
    check(net == c['netTenthMicroUsd'])
    check((c['input'] * rates['input'] - net + c['output'] * rates['output'] + 9) // 10 == c['microUsd'])

for segment, part in [('initial', calls[:1]), ('followups', calls[1:]), ('all', calls)]:
    m = g['metrics'][segment]
    if not part:
        check(m is None or m['calls'] == 0)
        continue
    metered = [c for c in part if 'input' in c]
    check(m['calls'] == sum('generationTrace' in c for c in part) and m['metered'] == len(metered))
    for field in ('countMs', 'generateMs', 'heldMicroUsd'):
        check(m[field] == sum(c.get(field, 0) for c in part))
    check(m['totalMicroUsd'] == sum(c['microUsd'] for c in metered))
    for key, field in [('input', 'input'), ('read', 'cacheRead'), ('write', 'cacheWrite'),
                       ('output', 'output'), ('reasoning', 'reasoning'),
                       ('netTenthMicroUsd', 'netSavingTenthMicroUsd')]:
        check(m[field] == (sum(c[key] for c in metered) if metered else None))
    if metered:
        check(m['cachedRequests'] == sum(c['read'] > 0 for c in metered))
        check(m['ordinary'] == m['input'] - m['cacheRead'] - m['cacheWrite'])
        check(m['inputTenthMicroUsd'] == rates['input'] * m['input'] - m['netSavingTenthMicroUsd'])
        print(segment, f"{m['cacheRead'] / m['input']:.2%}", m['totalMicroUsd'], 'microUSD')
m = g['metrics']['all']
check(m['totalMicroUsd'] == r['knownMicroUsd'] and m['heldMicroUsd'] == r['heldMicroUsd'])
check(r['knownMicroUsd'] + r['heldMicroUsd'] <= plan['maxMicroUsd'])
links = Counter(t['link'] for t in traces)
opening = [t['atMs']['writing'] - t['atMs']['opening'] for t in traces if 'writing' in t['atMs']]
print(links, 'opening ms', opening, sum(opening))

check(r['complete'] and r['stopped'] is None and r['counts'] == r['generations'] == 5)
check(all(t['http'] == 200 and t['fault'] is None and t['phase'] == 'complete'
          and t['peerPersistent'] for t in traces))
check(all(c['countStatus'] == c['status'] == 'ok' and
          c['cacheEvidence']['writeDetails'] == 'matched' for c in calls))
check(links == {'first': 1, 'same': 9} and opening == [435, 2, 1, 3, 4, 4, 2, 3, 3, 4])
check(m['countMs'] + m['generateMs'] == 18076 <= g['wallMs'] == 18137)
check(r['knownMicroUsd'] == 12703 and r['heldMicroUsd'] == 0)
check(m['netSavingTenthMicroUsd'] == 109064)
old = json.loads((root.parent / '2026-12-30-cache-fixed-02-results/receipts.json').read_text('utf-8'))
old_c = old['arms']['C']
old_ms = sum(c[t]['atMs']['writing'] - c[t]['atMs']['opening']
             for c in old_c['calls'] for t in ('countTrace', 'generationTrace'))
check(old_ms == 5431 and old_c['wallMs'] == 27793)
check([[c[k] for k in ('input', 'read', 'write')] for c in old_c['calls']] ==
      [[c[k] for k in ('input', 'read', 'write')] for c in calls])
print('PASS', r['knownMicroUsd'], 'microUSD', g['wallMs'], 'wall ms')
