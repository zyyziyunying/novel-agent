"""只复算固定轨迹 03 清单或隔离模拟输出，无需账户、网络或真实账本。"""
from collections import Counter
import hashlib
import json
from pathlib import Path
import sys


def check(ok, name):
    if not ok:
        raise SystemExit('复算不一致，' + name)


def encode(x, canonical=False):
    return json.dumps(x, ensure_ascii=False, sort_keys=canonical,
                      separators=(',', ':')).encode()


def sha(data):
    return hashlib.sha256(data).hexdigest()


def plan():
    here = Path(__file__).resolve().parent
    p = json.loads((here / 'fixed.json').read_text('utf-8'))
    old = json.loads((here.parent / '2026-12-30-cache-fixed-02' / 'fixed.json').read_text('utf-8'))
    check(sha(encode(old, True)) == '1d70770cc7fb129ede81d593a1832e8e86ca492d9d2880613f737ba0b18df57b', '02 指纹')
    for name, digest in p['sources'].items():
        check(sha(Path(name).read_bytes()) == digest, name)
    check(p['batch'] == 'openai-cache-sol-fixed-03' and p['previous'] == old['batch'], '批号')
    check(p['cacheReceiptPolicy'] == 'implicit-optional-explicit-required-1', '回执策略')
    check([t['arm'] for t in p['tasks']] == p['order'] == list('ABC'), '顺序')
    reserve = (4096*25 + 2048*100+9)//10
    check(p['rootMicroUsd'] == 5*reserve and p['maxMicroUsd'] == 15*reserve, '硬限额')
    check(p['maxCounts'] == p['maxGenerations'] == 15 and p['retries'] == 0, '次数')
    previous = {t['arm']: t for t in old['tasks']}
    for task in p['tasks']:
        arm = task['arm']
        prior = previous[arm]
        check(task['partition'] == f'novel-abc-03-fixed03-{arm}-sol'
              and task['id'] == f'fixed03/{arm}/sol', '分区')
        check(len(task['frames']) == 5, '帧数')
        for now, before in zip(task['frames'], prior['frames']):
            check(now['countSha256'] == before['countSha256'] and
                  now['generationSha256'] != before['generationSha256'], '报文')
        for key in ('id', 'partition', 'frames'):
            prior[key] = task[key]
    old.update(tasks=[previous[a] for a in 'ABC'], order=list('ABC'), batch=p['batch'],
               previous=p['previous'], sources=p['sources'], cacheReceiptPolicy=p['cacheReceiptPolicy'])
    check(encode(old, True) == encode(p, True), '冻结参数')
    return p


def mock(p, report):
    check(report['batch'] == 'mock-cache-sol-fixed-03' and report['complete'] is True, '模拟来源')
    check(report['counts'] == report['generations'] == 15 and len(report['attempts']) == 30, '完整轨迹')
    check(report['heldMicroUsd'] == 0 and report['knownMicroUsd'] == 15*2200, '模拟计费')
    rows = iter(report['attempts'])
    for task in p['tasks']:
        arm = task['arm']
        seen = Counter()
        for i, seal in enumerate(task['frames'], 1):
            c, g = next(rows), next(rows)
            for row in (c, g):
                check(row['state'] == 'ok' and row['run'] == 'leader' and
                      row['seal'] == seal and row['key'] == task['id'] + '/' + str(i)
                      and row['arm'] == arm and row['manifest'] == report['manifest'], '归属')
                check('fixture' in row['transport']['atMs'] and row['transport']['http'] is None, '模拟传输')
            check(c['kind'] == 'count' and c['reserve'] == 0 and
                  c['wireSha256'] == seal['countSha256'], '计数')
            check(g['kind'] == 'generate' and g['reserve'] == 30720 and
                  g['wireSha256'] == seal['generationSha256'], '生成')
            check(c['inputTokens'] == g['usage']['input'] == 600 and
                  g['usage']['output'] == 100 and g['usage']['microUsd'] == 2200, '模拟用量')
            evidence = g['cacheEvidence']
            shape = evidence['options']
            seen[shape] += 1
            if shape == 'object':
                mode = 'explicit' if arm == 'C' else 'implicit'
                check(g['cacheVerdict'] == 'confirmed' and g['cacheMode'] == mode and
                      evidence == dict(options='object', mode=mode, ttl='30m', comparison='absent',
                                       prewarm='absent', writeDetails='absent'), '明确回显')
            else:
                check(arm != 'C' and shape in ('absent', 'null') and
                      evidence == dict(options=shape, writeDetails='absent') and
                      'cacheMode' not in g and g['cacheVerdict'] == 'requestDefault', '缺省依据')
        check(set(seen) == ({'object'} if arm == 'C' else {'absent','null','object'}), '覆盖')
        print(arm, dict(seen))


if __name__ == '__main__':
    p = plan()
    report = json.load(sys.stdin)
    if report.get('mock') is True:
        mock(p, report)
    else:
        check(encode(report) == encode(p), '当前源码生成的清单')
    print(report['batch'], 'PASS', p['maxMicroUsd'], sha(encode(p, True)))
