"""离线检查 04 的 C 清单、旧 C 对齐、模拟传输与费用。只消费 plan 或 mock。"""
import hashlib
import json
from pathlib import Path
import sys


def check(ok, label):
    if not ok:
        raise SystemExit('04 复核失败，' + label)


def digest(obj):
    data = json.dumps(obj, sort_keys=True, separators=(',', ':'), ensure_ascii=False)
    return hashlib.sha256(data.encode()).hexdigest()


def manifest():
    here = Path(__file__).resolve().parent
    old = json.loads((here.parent / '2026-12-30-cache-fixed-03/fixed.json').read_text('utf-8'))
    check(digest(old) == 'd447632e7251fd17e09cb93adb894e77c34b877d2d00dc41e8314fe44c55fcf9', '03')
    p = json.loads((here / 'fixed.json').read_text('utf-8'))
    check(old['sources'].keys() == p['sources'].keys(), '源码范围')
    for path, sha in p['sources'].items():
        check(hashlib.sha256(Path(path).read_bytes()).hexdigest() == sha, path)
    check(p['batch'] == 'openai-cache-sol-fixed-04' and p['order'] == ['C'], '批号与范围')
    prior = old['tasks'][2]
    task, = p['tasks']
    check(task['id'] == 'fixed04/C/sol' and task['partition'] == 'novel-abc-04-fixed04-C-sol', '分区')
    check(len(task['frames']) == 5, '帧数')
    for a, b in zip(prior['frames'], task['frames']):
        check(a['countSha256'] == b['countSha256'] and
              a['generationSha256'] != b['generationSha256'], '逐帧摘要')
    for key in ('id', 'partition', 'frames'):
        prior[key] = task[key]
    for arm in ('A', 'B'):
        del old['cache'][arm]
    reserve = (4096 * 25 + 2048 * 100 + 9) // 10
    check(reserve == p['models'][0]['reserve'] == 30720, '预留')
    old.update(previous=old['batch'], batch=p['batch'], order=['C'], tasks=[prior],
               sources=p['sources'], maxMicroUsd=5 * reserve, batchSeconds=330,
               maxCounts=5, maxGenerations=5,
               connectionPolicy=dict(scope='serial-per-task', maxConnectionsPerHost=1,
                                     idleSeconds=15, diagnostics='local-port-continuity-1'))
    check(old == p and p['retries'] == 0, '冻结配置')
    return p


def rehearsal(p, r):
    check(r['batch'] == 'mock-cache-sol-fixed-04' and r['complete'] is True, '模拟批次')
    check(r['manifest'] == digest(dict(p, mode='mock', batch=r['batch'])), '模拟清单')
    check(r['counts'] == r['generations'] == 5 and len(r['attempts']) == 10, '次数')
    check(r['knownMicroUsd'] == 11000 and r['heldMicroUsd'] == 0, '模拟费用')
    check(list(r['cacheSummary']) == ['C'] and r['outcomes'][0]['kind'] == 'probe', '任务')
    rows = iter(r['attempts'])
    for i, seal in enumerate(p['tasks'][0]['frames'], 1):
        count, gen = next(rows), next(rows)
        for row in (count, gen):
            check(row['state'] == 'ok' and row['arm'] == 'C' and row['run'] == 'leader'
                  and row['seal'] == seal and row['manifest'] == r['manifest']
                  and row['key'] == f'fixed04/C/sol/{i}', '归属')
            t = row['transport']
            check('fixture' in t['atMs'] and t['link'] is t['peerPersistent'] is t['http'] is None,
                  '回调不得伪造真实连接')
        check(count['kind'] == 'count' and count['reserve'] == 0
              and count['wireSha256'] == seal['countSha256'], '计数')
        check(gen['kind'] == 'generate' and gen['reserve'] == 30720
              and gen['wireSha256'] == seal['generationSha256'], '生成')
        check(count['inputTokens'] == gen['usage']['input'] == 600
              and gen['usage']['microUsd'] == 2200, '用量')
        check(gen['cacheVerdict'] == 'confirmed' and gen['cacheMode'] == 'explicit'
              and gen['cacheEvidence']['ttl'] == '30m', '显式确认')


if __name__ == '__main__':
    plan = manifest()
    report = json.load(sys.stdin)
    if report.get('mock') is True:
        rehearsal(plan, report)
    else:
        check(report == plan, '当前源码清单')
    print(report['batch'], 'PASS', plan['maxMicroUsd'], digest(plan))
