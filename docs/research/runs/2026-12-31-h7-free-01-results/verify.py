"""Read-only audit of the stopped H7 autonomous run. No credentials or network."""
from collections import Counter
from datetime import datetime
import hashlib
import json
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
SEAL = 'c313392c602778e9f61ee1d51f7635929e76fb98a35e9bf0f9c5c4f7bb99addf'
RECEIPT = '3b9f8f7280307b1563efaf73268d711bed431d19454d755a86a7ac13f36e9e5b'


def encode(obj, canonical=False):
    return json.dumps(obj, ensure_ascii=False, sort_keys=canonical, separators=(',', ':')).encode()


def sha(data):
    return hashlib.sha256(data).hexdigest()


def digest(obj):
    return sha(encode(obj, True))


def units(text):
    return len(text.encode('utf-16-le')) // 2


def check(r):
    plan = json.loads((HERE.parent / '2026-12-31-h7-free-01/free.json').read_text())
    assert r['manifest'] == digest(plan) == SEAL
    assert r['batch'] == plan['batch'] and r['mock'] is False
    assert r['runnerSha256'] == sha((ROOT / 'agent/tool/h7_free_live.dart').read_bytes())
    for name, fingerprint in plan['sources'].items():
        assert sha((ROOT / name).read_bytes()) == fingerprint
    checked, started = [datetime.fromisoformat(r[k].replace('Z', '+00:00'))
                        for k in ('checkedUtc', 'startedUtc')]
    assert 0 <= (started - checked).total_seconds() < 600
    assert r['complete'] is False and r['stopped'] == 'invalid'
    assert r['counts'] == r['generations'] == len(r['pairs']) == 7
    assert len(r['attempts']) == 14 and r['held'] == 0
    assert r['tools'] == dict(T1=2, T2=2, T3=1)
    assert list(r['taskMs']) == ['T1', 'T2', 'T3']
    assert sum(r['taskMs'].values()) <= r['elapsedMs'] < 1500000
    totals = {k: Counter() for k in r['taskMs']}
    actions = ['search', 'search', 'answer'] * 2 + ['knowledge']
    last = 0
    for i, row in enumerate(r['pairs']):
        task = plan['tasks'][i // 3]
        k, step = task['id'], i % 3 + 1
        assert r['taskMs'][k] < task['seconds'] * 1000
        assert row['id'] == k and row['step'] == step and row['run'] == 'lead'
        assert row['partition'] == task['partitions'][0]
        if step == 1:
            assert all(row[key] == v for key, v in task['initial'].items())
        body = row['countBody']
        gen = dict(body, store=False, service_tier='default', max_output_tokens=2048,
                   prompt_cache_options={'mode': 'explicit'}, prompt_cache_key=row['partition'])
        assert sha(encode(body)) == row['countSha256'] and sha(encode(gen)) == row['generationSha256']
        assert units(encode(gen).decode()) == row['units'] <= 16384
        assert body['model'] == plan['model'] and body['reasoning'] == {'effort': 'high'}
        assert body['truncation'] == 'disabled' and 'prompt_cache_key' not in body
        assert all(s not in encode(gen).decode() for s in ('禁字', '私下密约', '密约已定', '只听船夫提过'))
        msgs = body['input']
        assert len(msgs) == step + 2
        marks = [j for j, m in enumerate(msgs) if isinstance(m['content'], list)]
        assert marks == row['marks'] == ([1] if step == 1 else [1, 2])
        head = json.loads(msgs[1]['content'][0]['text'])['task']
        assert not head['canEdit'] and head['selection']['text'] == task['selection']
        assert head['goal'] == task['goal'] and head['scope'] == task['scope']
        assert [t['name'] for t in head['tools']] == task['tools']
        for j, msg in enumerate(msgs[2:-1]):
            part = msg['content']
            event = json.loads(part[0]['text'] if isinstance(part, list) else part)['data']
            assert event['decision'] == r['pairs'][i - step + 1 + j]['decision']
            obs = event['observation']
            assert obs['matches'] == obs['scanned'] == [] and obs['gap'].startswith('noMatch')
        assert row['proposal'] == actions[i] and row['state'] == 'ok'
        assert row['cache'] == 'explicit-30m' and row['ttlDetail'] == 'matched'
        assert row['completion'] == dict(status='completed', reason='absent', errorPresent=False)
        for j, x in enumerate(r['attempts'][2*i:2*i+2]):
            assert x['ordinal'] == i+1 and (x['id'], x['step'], x['run']) == (k, step, 'lead')
            assert x['kind'] == ['count', 'generate'][j] and x['http'] == 200
            assert x['sha256'] == row[['countSha256', 'generationSha256'][j]]
            assert x['state'] == 'received' and x['ms'] < [15000, 45000][j]
            assert x['startMs'] >= last
            last = x['startMs'] + x['ms']
        u = row['usage']
        n, w, c, o = [u[f] for f in ('input', 'writes', 'cached', 'output')]
        assert n == row['inputTokens'] and 0 < n <= 8192 and 0 <= u['reasoning'] < o <= 2048
        assert c == w == 0
        assert u['microUsd'] == ((n-c-w)*20 + c + w*25 + o*100 + 9)//10 <= 40960
        totals[k].update(u)
    assert last <= r['elapsedMs']
    queries = [x['decision']['args']['query'] for x in r['pairs'] if x['proposal'] != 'answer']
    assert list(map(units, queries)) == [80, 81, 59, 2, 141] and queries[3] == '陈默'
    assert len(r['outcomes']) == 2
    review = json.loads((HERE / 'review.json').read_text())
    assert not review['complete'] and len(review['answers']) == 2
    for i, result in enumerate(r['outcomes']):
        answer = r['pairs'][3*i+2]['decision']
        assert answer['kind'] == 'answer' and answer['refs'] == [] and result['text'] == answer['text']
        assert result['read'] == [] and result['lookups'] == [dict(status='noMatch', count=0, more=False)]*2
        t = plan['tasks'][i]
        assert review['answers'][i] == dict(task=t['id'], question=t['goal'], selection=t['selection'],
                                           scope=t['scope'], text=result['text'])
    total = sum(totals.values(), Counter())
    assert total['microUsd'] == r['spent'] == 22062 <= 860160
    assert digest(r) == RECEIPT
    for k, t in totals.items():
        print(k, dict(t), r['taskMs'][k], 'ms')
    print('PASS 7 pairs, 22062 micro-USD, held 0, stopped after T3 proposal, no T4')


if __name__ == '__main__':
    if not __debug__ or sys.argv[1:] not in ([], ['--stdin']):
        raise SystemExit('python3 -B verify.py [--stdin] with assertions enabled')
    check(json.load(sys.stdin) if len(sys.argv) == 2 else json.loads((HERE / 'receipts.json').read_text()))
