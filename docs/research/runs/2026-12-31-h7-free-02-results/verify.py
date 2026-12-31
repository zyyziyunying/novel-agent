"""Offline audit of the single completed H7 autonomous-02 batch."""
from collections import Counter
from datetime import datetime
import hashlib
import json
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
PLAN = HERE.parent / '2026-12-31-h7-free-02/free.json'
SEAL = 'f47cb59cd5a2c1727f68801a33f0c594899a1162e92e0f50c49bd3fadc605a0c'
RUNNER = '38e795d2110048a08dd46518f4c4f30a78f10d7482c2b8c725f4ba320167d0e7'
RECEIPT = 'b18a080d9c23054d4cc4c2c22d581e8f9a63d047f820171e63d4af1b221e6185'


def sha(data):
    return hashlib.sha256(data).hexdigest()


def encode(obj, sort=False):
    return json.dumps(obj, ensure_ascii=False, sort_keys=sort, separators=(',', ':')).encode()


def digest(obj):
    return sha(encode(obj, True))


def units(text):
    return len(text.encode('utf-16-le')) // 2


def inspect_frame(t, row, step, events, policy):
    body = row['countBody']
    assert row['run'] == 'lead' and row['id'] == t['id'] and row['step'] == step
    assert row['partition'] == t['partitions'][0] and step <= t['leader']
    if step == 1:
        assert all(row[k] == v for k, v in t['initial'].items())
    gen = dict(body, store=False, service_tier='default', max_output_tokens=2048,
               prompt_cache_options={'mode': 'explicit'}, prompt_cache_key=row['partition'])
    assert sha(encode(body)) == row['countSha256'] and sha(encode(gen)) == row['generationSha256']
    wire = encode(gen).decode()
    assert units(wire) == row['units'] <= 16384
    assert all(s not in wire for s in ('禁字', '私下密约', '密约已定', '私信暗号藏在红烛下', 'criteria'))
    assert body['model'] == 'gpt-6.2-sol' and body['reasoning'] == {'effort': 'high'}
    assert body['truncation'] == 'disabled' and 'prompt_cache_key' not in body
    msgs = body['input']
    assert len(msgs) == step + 2
    marks = [j for j, msg in enumerate(msgs) if isinstance(msg['content'], list)]
    assert marks == row['marks'] == [1] + [i+1 for i in (1, 3, 7) if i < step]
    for i in marks:
        item, = msgs[i]['content']
        assert item['prompt_cache_breakpoint'] == {'mode': 'explicit'}
    head = json.loads(msgs[1]['content'][0]['text'])['task']
    assert head['selection']['text'] == t['selection'] and head['canEdit'] is False
    assert head['goal'] == t['goal'] and [x['name'] for x in head['tools']] == t['tools']
    if t['id'] != 'T4':
        assert head['scope'] == t['scope'] and head['policy'] == policy
    else:
        assert head['collaboration']['modes'] == ['fresh'] and '白鹭' not in wire
    tail = json.loads(msgs[-1]['content'])['remaining']
    assert tail['decisions'] == t['leader'] - step + 1
    assert 0 < tail['time'] <= t['seconds'] * 1000
    history = []
    for j, msg in enumerate(msgs[2:-1]):
        part = msg['content']
        event = json.loads(part[0]['text'] if isinstance(part, list) else part)
        assert event['event'] == j and event['data']['decision'] == events[j]['decision']
        history.append(event['data'])
    if history:
        assert history[:-1] == events[-1]['history']
    events.append({'decision': row['decision'], 'history': history})
    assert row['state'] == 'ok' and row['cache'] == 'explicit-30m' and row['ttlDetail'] == 'matched'
    assert row['completion'] == dict(status='completed', reason='absent', errorPresent=False)
    u = row['usage']
    n, w, c, o = (u[f] for f in ('input', 'writes', 'cached', 'output'))
    assert n == row['inputTokens'] and 0 < n <= 8192 and 0 <= u['reasoning'] < o <= 2048
    assert c == 0 and 0 <= w <= n
    assert u['microUsd'] == ((n-c-w)*20 + c + w*25 + o*100 + 9)//10 <= 40960
    return Counter(u)


def evidence(k, events, result):
    answer = events[-1]['decision']
    assert answer['kind'] == 'answer' and answer['text'] == result['text']
    assert answer['refs'] == result['refs'] == (['e1'] if k in ('T1', 'T3') else [])
    if k == 'T4':
        assert result['readers'] == 0 and result['reports'] == {} and answer['uses'] == result['uses'] == []
        return
    queries, hits, lookups, page = [], [], [], []
    for event in events[-1]['history']:
        d, o = event['decision'], event['observation']
        assert d['kind'] == 'tool'
        if d['name'] != 'read':
            assert d['name'] == ('knowledge' if k == 'T3' else 'search')
            term = d['args']['query']
            assert units(term) == 2
            queries.append(term)
            page = o['scanned']
            assert o['matches'] == [] and all(p['returned'] == 0 and 'ref' not in p for p in page)
            lookups.append(dict(status='ok' if page else 'noMatch', count=len(page), more=o['truncated']))
        else:
            hit, = o['matches']
            assert d['args'] == {key: hit[key] for key in ('chapter', 'version', 'start', 'end')}
            assert dict(d['args'], source=hit['source'], returned=0) in page
            assert hit['ref'] == 'e1' and hit['chapter'] == 2
            assert units(hit['quote']) == hit['end'] - hit['start']
            hits.append(hit)
    assert queries == (['陈默'] if k == 'T3' else ['陈默', '林舟'])
    assert lookups == result['lookups'] and hits == result['read']
    assert [x['count'] for x in lookups] == {'T1': [5, 1], 'T2': [0, 0], 'T3': [1]}[k]
    if k == 'T2':
        assert hits == []
        return
    hit, = hits
    if k == 'T1':
        assert hit['version'] == 'v2' and hit['source'] == 'prose'
        assert (hit['start'], hit['end']) == (192, 639)
        line = '陈默这个名字，林舟只听船夫提过。'
        assert hit['quote'][255-192:].startswith(line) and line in answer['text']
    else:
        assert hit['version'] == 'v2/' + digest(hit['quote']) and hit['source'] == 'fact'
        assert json.loads(hit['quote']) == dict(subject='陈默', property='姓名', value='只听说过名字', observer='林舟')
        assert '船夫' not in answer['text']


def check(r):
    p = json.loads(PLAN.read_text())
    assert digest(p) == r['manifest'] == SEAL and r['runnerSha256'] == RUNNER
    assert p['batch'] == r['batch'] == 'openai-h7-free-02'
    for path, pin in p['sources'].items():
        assert sha((ROOT / path).read_bytes()) == pin
    checked, started = [datetime.fromisoformat(r[k].replace('Z', '+00:00'))
                        for k in ('checkedUtc', 'startedUtc')]
    assert 0 <= (started - checked).total_seconds() < 600
    assert r['complete'] is True and r['mock'] is False and r['stopped'] is None
    assert r['counts'] == r['generations'] == len(r['pairs']) == 11 <= 21
    assert len(r['attempts']) == 22 and r['tools'] == dict(T1=3, T2=2, T3=2)
    assert [o['id'] for o in r['outcomes']] == p['order']
    assert sum(r['taskMs'].values()) <= r['elapsedMs'] < 1500000
    review = json.loads((HERE / 'review.json').read_text())
    assert review['complete'] and len(review['answers']) == 4
    total = Counter()
    i = last = 0
    for t, size, result, brief in zip(p['tasks'], [4, 3, 3, 1], r['outcomes'], review['answers']):
        k = t['id']
        assert r['taskMs'][k] < t['seconds'] * 1000
        assert brief == dict(task=k, question=t['goal'], selection=t['selection'],
                             scope=t['scope'], text=result['text'])
        events, subtotal = [], Counter()
        for step in range(1, size+1):
            row = r['pairs'][i]
            assert total['microUsd'] + subtotal['microUsd'] + 40960 <= 860160
            subtotal.update(inspect_frame(t, row, step, events, p['retrieval']['policy']))
            for j, x in enumerate(r['attempts'][2*i:2*i+2]):
                assert x['ordinal'] == i+1 and (x['id'], x['step'], x['run']) == (k, step, 'lead')
                assert x['kind'] == ['count', 'generate'][j] and x['http'] == 200
                assert x['sha256'] == row[['countSha256', 'generationSha256'][j]]
                assert x['state'] == 'received' and x['ms'] < [15000, 45000][j]
                assert x['startMs'] >= last
                last = x['startMs'] + x['ms']
            i += 1
        evidence(k, events, result)
        assert subtotal['microUsd'] <= t['maxMicroUsd']
        total.update(subtotal)
        print(k, dict(subtotal), r['taskMs'][k], 'ms')
    assert last <= r['elapsedMs'] and r['held'] == 0
    assert total['microUsd'] == r['spent'] == 34821 and total['writes'] == 1686
    assert digest(r) == RECEIPT
    print('PASS 11 pairs, 4 answers, 34821 micro-USD, held 0')


if __name__ == '__main__':
    if not __debug__ or sys.argv[1:] not in ([], ['--stdin']):
        raise SystemExit('python3 -B verify.py [--stdin] with assertions enabled')
    check(json.load(sys.stdin) if len(sys.argv) == 2 else json.loads((HERE / 'receipts.json').read_text()))
