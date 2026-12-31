"""只接受自主 02 计划或完整离线双读者演练。真实决策不要求遵循模拟次序。"""
from collections import Counter
import hashlib
import json
from pathlib import Path
import sys


def check(ok, reason):
    if not ok:
        raise SystemExit('自主 02 校验失败，' + reason)


def digest(obj):
    raw = json.dumps(obj, ensure_ascii=False, sort_keys=True, separators=(',', ':'))
    return hashlib.sha256(raw.encode()).hexdigest()


def manifest():
    here = Path(__file__).resolve().parent
    plan = json.loads((here / 'free.json').read_text('utf-8'))
    old = json.loads((here.parent / '2026-12-30-cache-fixed-04/free.json').read_text('utf-8'))
    check(digest(old) == '55ae07a2d3898a9f0b3cb723ef4d7fe3880db7f22da0e7e3650640b0b3690885', '旧版')
    check(old['sources'].keys() == plan['sources'].keys(), '源码范围')
    for name, value in plan['sources'].items():
        check(hashlib.sha256(Path(name).read_bytes()).hexdigest() == value, name)
    task, = [t for t in old['tasks'] if t['arm'] == 'C']
    task.update(id='free02/C/sol', partition='novel-free02-C-sol-leader')
    policy = dict(scope='serial-per-run', maxConnectionsPerHost=1, idleSeconds=15,
                  diagnostics='local-port-continuity-1')
    cache = old['cache']
    del cache['A'], cache['B']
    cache.update(isolateByRun=True, reader='explicit-no-breakpoints',
                 readerPartitions=['novel-free02-C-sol-reader-1', 'novel-free02-C-sol-reader-2'])
    old.update(supersedes=old['batch'], batch='openai-cache-sol-free-02', base='0d4207e',
               sources=plan['sources'], order=['C'], tasks=[task], connectionPolicy=policy,
               maxCounts=9, maxGenerations=9, maxMicroUsd=276480, batchSeconds=600)
    check(old == plan, '题面、权限、策略或限额')
    model, = plan['models']
    limit = plan['leaderLimit'] + plan['childRequests'] * plan['maxChildren']
    cost = (4096 * 25 + 2048 * 100 + 9) // 10
    check(cost == model['reserve'] and limit == task['requests'] == 9 and plan['retries'] == 0
          and limit * cost == plan['maxMicroUsd'] == plan['rootMicroUsd'], '预算')
    return plan


def check_mock(plan, r):
    batch = 'mock-cache-sol-free-02'
    check(r['batch'] == batch and r['manifest'] == digest(dict(plan, mode='mock', batch=batch)),
          '演练清单')
    check(r['complete'] and r['counts'] == r['generations'] == 9 and len(r['attempts']) == 18,
          '演练覆盖')
    assessment = r['assessment']
    check(all(assessment[k] for k in ('independentSessions', 'twoSourcedReports', 'bothDispositions')),
          '独立报告与处置')
    outcome, = r['outcomes']
    readers = {j['run'] for j in outcome['readers']}
    check(len(readers) == 2 and all(j['mode'] == 'fresh' for j in outcome['readers']), '读者身份')
    check(readers == set(outcome['consumed']) == {u['run'] for u in outcome['uses']}, '引用归属')
    pending, totals = {}, Counter()
    for a in r['attempts']:
        run, key, t = a['run'], a['key'], a['transport']
        check(a['manifest'] == r['manifest'] and a['state'] == 'ok' and a['arm'] == 'C'
              and run in readers | {'leader'}, '运行归属')
        check('fixture' in t['atMs'] and t['http'] is t['link'] is t['peerPersistent'] is None, '模拟传输')
        if a['kind'] == 'count':
            check(run not in pending and a['reserve'] == 0 and a['wireSha256'] == a['seal']['countSha256'],
                  '计数绑定')
            pending[run] = a
        else:
            c = pending.pop(run)
            check(a['kind'] == 'generate' and c['key'] == key and a['seal'] == c['seal']
                  and a['wireSha256'] == c['seal']['generationSha256'] and a['reserve'] == 30720,
                  '生成绑定')
            check(a['cacheMode'] == 'explicit' and a['cacheVerdict'] == 'confirmed'
                  and a['cacheEvidence']['ttl'] == '30m', '显式回显')
            check(c['inputTokens'] == a['usage']['input'] == 600
                  and a['usage']['output'] == 100 and a['usage']['microUsd'] == 2200, '模拟费用')
            totals[run] += 1
    check(not pending and totals['leader'] == 5 and all(totals[j] == 2 for j in readers), '分运行计数')
    summary = r['cacheSummary']['C']
    check('connectionsByRun' not in summary and summary['combined']['initial']['calls'] == 3
          and summary['combined']['followups']['calls'] == 6, '首轮与续轮')
    check(r['knownMicroUsd'] == summary['combined']['all']['totalMicroUsd'] == 19800
          and r['heldMicroUsd'] == 0, '核账')


if __name__ == '__main__':
    p = manifest()
    data = json.load(sys.stdin)
    if data.get('mock') is True:
        check_mock(p, data)
    else:
        check(data == p, '源码清单')
    print(data['batch'], 'PASS', p['maxMicroUsd'], digest(p))
