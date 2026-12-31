"""核对 02 清单或公开 mock 摘要。只读归档与标准输入，不访问真实账本或网络。"""
from collections import Counter
import hashlib
import json
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
PREVIOUS = HERE.parent / '2026-12-30-cache-preflight'


def check(value, label):
    if not value:
        raise SystemExit('不匹配，' + label)


def encode(data, canonical=False):
    return json.dumps(data, ensure_ascii=False, sort_keys=canonical,
                      separators=(',', ':')).encode()


def sha(data):
    return hashlib.sha256(data).hexdigest()


def verify_plan(track):
    p, old = [json.loads((root / (track + '.json')).read_text(encoding='utf-8'))
              for root in (HERE, PREVIOUS)]
    fixed = track == 'fixed'
    n = 5 if fixed else 9
    check(p['diagnostics'] == 'local-stages-1', '观测协议')
    for path, fingerprint in p['sources'].items():
        check(sha(Path(path).read_bytes()) == fingerprint, path)
    check(p['maxCounts'] == p['maxGenerations'] == 3*n and p['retries'] == 0, '次数')
    reserve = (4096*25 + 2048*100+9)//10
    check(p['rootMicroUsd'] == n*reserve and p['maxMicroUsd'] == 3*n*reserve, '金额')
    if fixed:
        check(sha(encode(old, True)) == 'f8b33bde8bb6b923b3c7df24fdac80f9645a6023c3c72fefdf41719acac089a0', '01 指纹')
        check(p['batch'] == 'openai-cache-sol-fixed-02' and p['previous'] == old['batch'], '批号')
        check(p['order'] == list('CAB') and len(p['tasks']) == 3, '顺序')
        for t, prior in zip(p['tasks'], old['tasks']):
            a = prior['arm']
            check(t['id'] == f'fixed02/{a}/sol' and t['partition'] == f'novel-abc-02-fixed02-{a}-sol', '分区')
            check(len(t['frames']) == 5, '帧数')
            for f, prev in zip(t['frames'], prior['frames']):
                check(f['countSha256'] == prev['countSha256'] and
                      f['generationSha256'] != prev['generationSha256'], '报文摘要')
            for k in ('id', 'partition', 'frames'):
                prior[k] = t[k]
        old.update(batch=p['batch'], previous=p['previous'])
    old.update(sources=p['sources'], diagnostics=p['diagnostics'])
    check(encode(old, True) == encode(p, True), '其余字段必须原样保留')
    return p


def verify_mock(report, p):
    check(report['mock'] is True and report['complete'] is True and
          report['batch'] == p['batch'].replace('openai-', 'mock-', 1), '模拟来源')
    check(report['counts'] == report['generations'] == p['maxGenerations'] and
          report['heldMicroUsd'] == 0, '模拟计量')
    counts, totals = {}, Counter()
    for row in report['attempts']:
        k, a, t = row['key'], row['arm'], row['transport']
        task = p['tasks'][p['order'].index(a)]
        check(row['state'] == 'ok' and row['manifest'] == report['manifest']
              and row['root'] == task['id'], '请求归属')
        check(set(t) == {'phase','atMs','http','fault','receivedBytes'} and
              t['phase']=='complete' and t['fault'] is None and t['http'] is None
              and 'fixture' in t['atMs'] and t['receivedBytes']==0, '模拟阶段')
        if row['kind']=='count':
            check(k not in counts and row['wireSha256']==row['seal']['countSha256']
                  and row['reserve']==0, '计数')
            counts[k]=row
            continue
        c = counts.pop(k)
        check(row['kind']=='generate' and row['seal']==c['seal'] and row['run']==c['run']
              and row['wireSha256']==row['seal']['generationSha256'] and row['reserve']==30720
              and row['cacheMode']==('explicit' if a=='C' else 'implicit'), '生成')
        if p['track']=='fixed':
            check(row['run']=='leader' and row['seal']==task['frames'][totals[a]], '模板与帧')
        totals[a]+=1
    check(not counts and totals == {t['arm']:t['requests'] for t in p['tasks']}
          and report['knownMicroUsd']==2200*p['maxGenerations'], '回执')


if __name__ == '__main__':
    arg = json.load(sys.stdin)
    plan = verify_plan('fixed' if '-fixed-' in arg['batch'] else 'free')
    if arg.get('mock') is True:
        verify_mock(arg, plan)
    else:
        check(encode(plan)==encode(arg), '实际计划')
    print(arg['batch'], 'PASS', plan['maxMicroUsd'], sha(encode(plan, True)))
