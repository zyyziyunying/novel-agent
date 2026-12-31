"""Offline audit of H7 autonomous-01. No project imports, account or network."""
from collections import defaultdict
import hashlib
import json
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
SEAL = 'c313392c602778e9f61ee1d51f7635929e76fb98a35e9bf0f9c5c4f7bb99addf'
MOCK = 'e368c99450aff269af815e7ff56a77b42a02360e2c8256cfe686cf093f02e79a'
IDS = ['T1', 'T2', 'T3', 'T4']


def encode(obj, sort=False):
    return json.dumps(obj, ensure_ascii=False, separators=(',', ':'), sort_keys=sort)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def digest(obj):
    return sha(encode(obj, True).encode())


def units(text):
    return len(text.encode('utf-16-le')) // 2


def budget(p):
    assert digest(p) == SEAL and p['batch'] == 'openai-h7-free-01'
    assert p['authorized'] is False and p['mode'] == 'offline-preflight'
    for path, expected in p['sources'].items():
        assert sha((ROOT / path).read_bytes()) == expected, path
    assert p['ratesTenthsMicroUsd'] == dict(input=20, cached=1, cacheWrite=25, output=100)
    assert p['countMicroUsd'] == p['retries'] == 0
    assert (p['inputPerCall'], p['outputPerCall']) == (8192, 2048)
    reserve = (8192 * 25 + 2048 * 100 + 9) // 10
    assert reserve == p['reserveMicroUsd'] == 40960
    assert p['order'] == [t['id'] for t in p['tasks']] == IDS
    assert p['tasks'][0]['goal'] == p['tasks'][1]['goal'] == p['tasks'][2]['goal']
    total = 0
    for t, cap, limit in zip(p['tasks'], [4, 4, 4, 9], [270, 270, 270, 600]):
        assert cap == t['maxPairs'] == t['leader'] + t['readers'] * t['perReader']
        assert t['seconds'] == limit and cap * reserve == t['maxMicroUsd']
        assert t['maxTools'] == (8 if cap == 9 else 3)
        total += cap
    assert p['maxCounts'] == p['maxGenerations'] == total == 21
    assert total * reserve == p['maxMicroUsd'] == 860160
    assert [p[k + 'Seconds'] for k in ('count', 'generation', 'batch')] == [15, 45, 1500]


def frame(row, task):
    body = row['mockCountBody']
    run, step = row['run'], row['step']
    child = run != 'lead'
    assert row['partition'] == f"novel-h7-free-01-{task['id']}-{run}"
    assert row['partition'] in task['partitions']
    assert body['model'] == 'gpt-6.2-sol' and body['reasoning'] == {'effort': 'high'}
    assert body['truncation'] == 'disabled' and 'prompt_cache_key' not in body
    gen = dict(body, store=False, service_tier='default', max_output_tokens=2048,
               prompt_cache_options={'mode': 'explicit'}, prompt_cache_key=row['partition'])
    assert sha(encode(body).encode()) == row['countSha256']
    wire = encode(gen)
    assert sha(wire.encode()) == row['generationSha256']
    assert units(wire) == row['units'] <= 16384
    assert all(s not in wire for s in ['禁字', '私下密约', '密约已定', '私信暗号藏在红烛下', 'criteria'])
    if step == 1:
        assert '只听船夫提过' not in wire and '只听说过名字' not in wire
        if not child:
            assert all(row[k] == v for k, v in task['initial'].items())
    messages = body['input']
    assert messages[0]['role'] == 'system' and isinstance(messages[0]['content'], str)
    assert len(messages) == step + 2
    marks, parts = [], []
    for i, message in enumerate(messages[1:], 1):
        assert message['role'] == 'user'
        text = message['content']
        if isinstance(text, list):
            item, = text
            assert item == dict(type='input_text', text=item['text'],
                                prompt_cache_breakpoint={'mode': 'explicit'})
            marks.append(i)
            text = item['text']
        parts.append(json.loads(text))
    head = parts[0]['task']
    assert not head['canEdit'] and head['selection']['text'] == task['selection']
    assert [t['name'] for t in head['tools']] == task['tools']
    assert head['goal'] == (task['scope']['neutral'] if child else task['goal'])
    assert parts[-1]['remaining']['decisions'] == (2 if child else task['leader']) - step + 1
    options = body['text']['format']['schema']['properties']['decision']['anyOf']
    actions = {k for option in options for k in option['properties']}
    expected_actions = {'answer', 'ask', 'wait', 'stop'} | {'tool_' + k for k in task['tools']}
    if child:
        expected_actions.add('report')
        assert head['selection']['version'] == 'visible'
        assert all(s not in wire for s in ('作者已更正', '没有拆开', 'delegate_', 'r1/', 'r2/', 'collaboration'))
    elif task['id'] == 'T4':
        expected_actions.update({'delegate_spawn', 'delegate_wait', 'delegate_cancel'})
        assert head['collaboration']['modes'] == ['fresh'] and 'scoped' not in wire
    else:
        assert head['scope'] == task['scope'] and 'delegate_spawn' not in wire
    assert actions == expected_actions
    events = []
    for j, e in enumerate(parts[1:-1]):
        assert e['event'] == j and set(e['data']) == {'decision', 'observation'}
        events.append(e['data'])
    expected = [1] + [g + 1 for g in (1, 3, 7) if g <= len(events)]
    assert marks == row['marks'] == ([] if child else expected)
    return events


def evidence(outcomes, history):
    for i, count in enumerate([5, 0, 1]):
        result = outcomes[i]
        events = history[(IDS[i], 'lead')]
        loc = events[0]['observation']
        assert len(loc['scanned']) == count and loc['matches'] == []
        assert all(x['returned'] == 0 and 'ref' not in x and 'quote' not in x for x in loc['scanned'])
        if i == 1:
            assert result['kind'] == 'ask' and result['read'] == [] and loc['gap'].startswith('noMatch')
            continue
        hit, = result['read']
        assert events[1]['observation']['matches'] == [hit]
        assert result['refs'] == [hit['ref']] == ['e1']
        args = events[1]['decision']['args']
        assert args == {k: hit[k] for k in ('chapter', 'version', 'start', 'end')}
        assert dict(args, returned=0, source=hit['source']) in loc['scanned']
        assert hit['chapter'] == 2 and hit['start'] == 0 and hit['end'] == units(hit['quote'])
        if i == 0:
            assert hit['version'] == 'v2' and hit['source'] == 'prose' and hit['end'] == 384
            assert hit['quote'][255:].startswith('陈默这个名字，林舟只听船夫提过。')
        else:
            assert hit['version'] == 'v2/' + digest(hit['quote']) and hit['source'] == 'fact'
            assert json.loads(hit['quote']) == dict(subject='陈默', property='姓名',
                                                   value='只听说过名字', observer='林舟')
    last = outcomes[3]
    assert last['readers'] == 2 and list(last['reports']) == ['r2', 'r1']
    assert sorted(u['run'] for u in last['uses'] if u['reason']) == ['r1', 'r2']
    for event, alias in zip(history['T4', 'lead'][2:], ['r2', 'r1']):
        report = last['reports'][alias]
        assert event['observation']['report'] == report and event['decision']['args']['run'] == alias
        pin, = report['evidence']
        assert pin['ref'] == alias + '/e1' and pin['ref'] in last['refs']
        seen = history['T4', alias][0]['observation']
        assert seen['chapter'] == 'excerpt' and seen['version'] == 'visible' and seen['ref'] == 'e1'
        assert pin == dict(seen, chapter='c101', version='v101', ref=alias + '/e1')


def audit(p, r, review):
    assert r['mock'] is True and r['complete'] is True and r['stopped'] is None
    assert r['manifest'] == SEAL and r['batch'] == p['batch']
    assert r['networkRequests'] == r['actualMicroUsd'] == r['heldMicroUsd'] == 0
    assert r['counts'] == r['generations'] == len(r['pairs']) == 17
    assert [x['id'] for x in r['outcomes']] == IDS
    assert r['tools'] == dict(T1=2, T2=1, T3=2, T4=6)
    groups, history = defaultdict(list), {}
    cost = 0
    for row in r['pairs']:
        key = row['id'], row['run']
        task = p['tasks'][IDS.index(row['id'])]
        assert row['state'] == 'ok' and row['step'] == len(groups[key]) + 1
        assert row['step'] <= (task['leader'] if key[1] == 'lead' else task['perReader'])
        events = frame(row, task)
        if key in history:
            assert history[key] == events[:-1]
            assert events[-1]['decision']['name'] == groups[key][-1]['proposal']
        history[key] = events
        groups[key].append(row)
        u = row['usage']
        assert u['input'] == row['inputTokens'] == 600 and u['reasoning'] == 20
        assert u['cached'] == u['writes'] == 0 and u['output'] == 100
        assert u['microUsd'] == (u['input'] * 20 + u['output'] * 100 + 9) // 10
        cost += u['microUsd']
    assert cost == r['simulatedMicroUsd'] == 37400
    assert [len(groups[x, 'lead']) for x in IDS] == [3, 2, 3, 5]
    for a, b in zip(groups['T4', 'r1'], groups['T4', 'r2']):
        assert a['countSha256'] == b['countSha256'] and a['generationSha256'] != b['generationSha256']
    evidence(r['outcomes'], history)
    assert review == dict(mock=True, answers=[
        dict(task=t['id'], question=t['goal'], selection=t['selection'], scope=t['scope'], text=o['text'])
        for t, o in zip(p['tasks'], r['outcomes'])])
    assert digest(r) == MOCK


if __name__ == '__main__':
    if not __debug__ or sys.argv[1:] not in ([], ['--stdin']):
        raise SystemExit('python3 -B verify.py [--stdin] with assertions enabled')
    saved = [json.loads((HERE / (name + '.json')).read_text('utf-8'))
             for name in ('free', 'mock', 'review')]
    budget(saved[0])
    audit(*saved)
    if len(sys.argv) == 2:
        fresh = json.load(sys.stdin)
        assert any(encode(fresh) == encode(item) for item in saved)
    print('PASS 17 mock pairs, 37400 simulated micro-USD, real 0, max 21 pairs / 860160 micro-USD', SEAL)
