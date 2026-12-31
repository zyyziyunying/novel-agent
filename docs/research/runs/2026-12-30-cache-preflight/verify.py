"""从仓库根目录接收 cache-{fixed,free}-{plan,mock} 的 JSON，只核公开演练或清单。"""
from collections import Counter
import hashlib
import json
from pathlib import Path
import sys


def check(ok, category):
    if not ok:
        raise SystemExit(f'核对失败，{category}')


def encode(value, sort=False):
    return json.dumps(value, sort_keys=sort, ensure_ascii=False,
                      separators=(',', ':')).encode('utf-8')


def sha(data):
    return hashlib.sha256(data).hexdigest()


def main():
    arg = json.load(sys.stdin)
    mock = arg.get('mock') is True
    batch = arg['batch']
    track = 'fixed' if '-fixed-' in batch else 'free'
    fixed = track == 'fixed'
    p = json.loads(Path(__file__).with_name(track + '.json').read_text('utf-8'))
    check(p['mode'] == 'live' and p['batch'] == f'openai-cache-sol-{track}-01', '批号')
    check(p['endpoint'] == 'https://api.openai.com/v1/responses'
          and p['countEndpoint'] == p['endpoint'] + '/input_tokens', '地址')
    for path, fingerprint in p['sources'].items():
        check(sha(Path(path).read_bytes()) == fingerprint, path)
    rates = dict(input=20, cached=1, cacheWrite=25, output=100)
    reserve = (4096 * rates['cacheWrite'] + 2048 * rates['output'] + 9) // 10
    check(p['models'] == [dict(model='gpt-6.2-sol', ratesTenthMicroUsd=rates,
                              reserve=reserve)], '费率')
    n = 5 if fixed else 9
    check(p['maxCounts'] == p['maxGenerations'] == n * 3 and
          p['maxMicroUsd'] == n * 3 * reserve and p['rootMicroUsd'] == n * reserve
          and p['outputPerCall'] == 2048 and p['inputPerCall'] == 4096
          and p['retries'] == 0 and p['cache']['ttl'] == '30m'
          and not p['cache']['prewarm'] and not p['cache']['fallback'], '限额')
    tasks = p['tasks']
    check([t['arm'] for t in tasks] == p['order'] == list('CAB' if fixed else 'BAC')
          and len({t['partition'] for t in tasks}) == 3
          and len({(t['goal'], t['text']) for t in tasks}) == 1, '顺序与同题')
    for t in tasks:
        check(t['requests'] == n and not t['edit'] and t['delegate'] != fixed
              and t['prior'] is None and t['model'] == 'gpt-6.2-sol', '授权')
    if fixed:
        check(encode(p['trace']) == encode(json.loads(Path(
            'tool/model_settings/cache-sol-fixed.json').read_text('utf-8'))), '轨迹')
    if not mock:
        check(encode(arg) == encode(p), '冻结清单或字段顺序')
    else:
        check(batch == f'mock-cache-sol-{track}-01' and arg['complete'] is True
              and arg['heldMicroUsd'] == 0 and arg['generations'] == arg['counts'] == n*3, '模拟')
        counts = {}
        totals = Counter()
        cost = 0
        for row in arg['attempts']:
            arm, key = row['arm'], row['key']
            check(row['manifest'] == arg['manifest'] and row['state'] == 'ok'
                  and row['root'] == f'{track}/{arm}/sol', '归属')
            if row['kind'] == 'count':
                check(key not in counts and row['reserve'] == 0 and row['wireSha256']
                      == row['seal']['countSha256'], '计数')
                counts[key] = row
                continue
            c = counts.pop(key)
            check(c['seal'] == row['seal'] and c['run'] == row['run']
                  and row['kind'] == 'generate' and row['reserve'] == reserve
                  and row['wireSha256'] == c['seal']['generationSha256']
                  and row['cacheMode'] == ('explicit' if arm == 'C' else 'implicit'), '生成')
            if fixed:
                t = tasks[p['order'].index(arm)]
                check(row['run'] == 'leader' and row['seal'] == t['frames'][totals[arm]], '冻结报文')
            u = row['usage']
            check(u['input'] == c['inputTokens'] == 600 and u['output'] == 100
                  and u['cached'] == u['writes'] == 0, '合成用量')
            cost += (u['input'] * rates['input'] + u['output'] * rates['output']) // 10
            totals[arm] += 1
        check(not counts and totals == {arm: n for arm in 'ABC'}
              and cost == arg['knownMicroUsd'], '整批')
    print(batch, 'PASS', 'limitMicroUsd', p['maxMicroUsd'], 'manifest', sha(encode(p, True)))


if __name__ == '__main__':
    main()
