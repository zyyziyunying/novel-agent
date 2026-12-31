"""核对自主 02 脱敏回执、逐笔费用、连接和各自轮次，无需凭证或网络。"""
from collections import Counter
import hashlib
import json
from pathlib import Path


def check(ok):
    if not ok:
        raise SystemExit('自主 02 记录不一致')


root = Path(__file__).resolve().parent
p = json.loads((root.parent / '2026-12-31-cache-free-02/free.json').read_text('utf-8'))
r = json.loads((root / 'receipts.json').read_text('utf-8'))
wire = json.dumps(p, sort_keys=True, ensure_ascii=False, separators=(',', ':')).encode()
check(hashlib.sha256(wire).hexdigest() == r['manifest'])
check(r['batch'] == p['batch'] == 'openai-cache-sol-free-02' and r['complete'] and r['stopped'] is None)
check(r['counts'] == r['generations'] == p['maxGenerations'] == p['maxCounts'] == 9)
check(r['heldMicroUsd'] == 0 and p['retries'] == 0)
rates = p['models'][0]['ratesTenthMicroUsd']


def verify_series(label, m, calls):
    check(m['calls'] == m['metered'] == len(calls) and m['failures'] == m['heldMicroUsd'] == 0)
    totals = Counter()
    for c in calls:
        u = c['usage']
        n, read, writes, out = u['input'], u['cached'], u['writes'], u['output']
        check(0 <= read and 0 <= writes and read + writes <= n == c['counted'] <= p['inputPerCall'])
        check(0 <= u['reasoning'] <= out <= p['outputPerCall'])
        net = read * (rates['input'] - rates['cached']) - writes * (rates['cacheWrite'] - rates['input'])
        cost = n * rates['input'] - net
        check(u['microUsd'] == (cost + out * rates['output'] + 9) // 10)
        totals.update(dict(input=n, output=out, reasoning=u['reasoning'], cachedRequests=int(read > 0),
                           cacheRead=read, cacheWrite=writes, ordinary=n-read-writes,
                           inputTenthMicroUsd=cost, netSavingTenthMicroUsd=net, totalMicroUsd=u['microUsd'],
                           countMs=c['count']['ms'], generateMs=c['generation']['ms']))
    check(all(m[k] == v for k, v in totals.items()))
    print(label, f"{m['cacheRead'] / m['input']:.2%}", m['totalMicroUsd'], 'microUSD')


orders = []
combined = dict(initial=[], followups=[], all=[])
for name in ('leader', 'reader1', 'reader2'):
    group = r['sessions'][name]
    calls = group['calls']
    leader = name == 'leader'
    check([c['action'] for c in calls] == (['spawn', 'spawn', 'wait', 'wait', 'answer']
                                          if leader else ['selection', 'report']))
    check([c['breakpoints'] for c in calls] == ([1, 2, 3, 4, 4] if leader else [0, 0]))
    if not leader:
        report = r['reports'][name]
        check(report['adopt'] and report['reason'] and report['evidence'] == p['tasks'][0]['text'])
    seq = [c[k] for c in calls for k in ('countOrder', 'generateOrder')]
    check(sorted(seq) == seq)
    orders.extend(seq)
    traces = [c[k] for c in calls for k in ('count', 'generation')]
    check([t['link'] for t in traces] == ['first'] + ['same'] * (len(traces) - 1))
    check(all(t['http'] == 200 and t['persistent'] and 0 <= t['openingMs'] <= t['ms'] for t in traces))
    check(group['connections'] == dict(first=1, same=len(traces)-1, changed=0, unknown=0, peerClose=0,
                                       openingMs=sum(t['openingMs'] for t in traces)))
    check(all(c['mode'] == 'explicit' and c['ttl'] == '30m' for c in calls))
    written = 0
    for c in calls:
        check(c['usage']['cached'] == written)
        written += c['usage']['writes']
    for segment, part in [('initial', calls[:1]), ('followups', calls[1:]), ('all', calls)]:
        verify_series(name + '/' + segment, group['metrics'][segment], part)
        combined[segment].extend(part)
check(sorted(orders) == list(range(1, 19)))
for segment, part in combined.items():
    verify_series('combined/' + segment, r['combined'][segment], part)
check(r['knownMicroUsd'] == r['combined']['all']['totalMicroUsd'] == 22544 <= p['maxMicroUsd'])
check(r['firstResultMs'] == 20875 <= r['wallMs'] == 20880)
print('PASS', r['knownMicroUsd'], 'microUSD', r['wallMs'], 'wall ms')
