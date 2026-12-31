"""Rebuild H7.5 evidence, controls, folded wires, checksums and threshold gates."""
import copy
import hashlib
import json
import math
import sys
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
PLAN = json.loads((HERE / 'cases.json').read_text())
S8 = json.loads((HERE.parents[3] / 'tool/s8/case.json').read_text())
BASE = json.loads((HERE.parent / '2026-12-31-h72/template.json').read_text())
GAP = '仅覆盖已读范围，未读到不能证明不存在'
PROBES = {p['id']: p for p in PLAN['probes']}
CLOCKS = ['basisUs', 'catalogUs', 'buildUs', 'wireUs']


def encode(value, sort=False):
    return json.dumps(value, ensure_ascii=False, sort_keys=sort, separators=(',', ':'))


def digest(value):
    return hashlib.sha256(encode(value, True).encode()).hexdigest()


def read(path):
    return [json.loads(line) for line in path.read_text().splitlines()]


def check_ferry(path):
    rows = read(path)
    assert [r['id'] for r in rows] == [b['id'] for b in PLAN['branches']]
    result = {r['id']: r for r in rows}
    for branch in PLAN['branches']:
        assert result[branch['id']]['result'] == branch['expected']
    assert result['near']['matches'] == 0 and result['omitted']['matches'] > 0
    assert result['private']['status'] == 'noMatch' and result['private']['calls'] == 0
    for name, source in [('direct', 'prose'), ('belief', 'fact')]:
        r = result[name]
        assert (r['chapter'], r['source'], r['calls']) == (2, source, 2)
    a, b = result['team'], result['restart']
    assert dict(a, id='restart') == b
    assert a['calls'] == 10 and a['budget']['requests'] == 0
    assert a['budget']['held'] == a['budget']['unknown'] == 0
    assert a['reports'] == dict(zip(['r1', 'r2'], PLAN['use'])) and a['consumed'] == ['r2', 'r1']
    assert a['ranges'] == [[1, 1]] and a['undo']
    chapter, version, start, end = PLAN['origin']
    quote = ('潮' * start + PLAN['testimony']).ljust(900, '雨')
    assert quote[start:end] == PLAN['testimony']
    assert a['citation'] == dict(chapter=chapter, id=f'c{chapter}', version=version, start=192,
                                 end=639, source='prose', digest=digest(quote[192:639]), ref='lead/e2-1')
    start, end = PLAN['selection']
    assert digest(PLAN['original'][:start] + PLAN['replacement'] + PLAN['original'][end:]) == a['body']
    assert result['revoke']['calls'] == 9 and result['revoke']['ranges'] == a['ranges']
    for name in ('none', 'before', 'after'):
        r = result[name]
        line, witness = S8['chapters'][2], S8['edits']['witness']
        if name == 'before':
            line = witness + line
        if name == 'after':
            line += witness
        assert r['retelling'] == line.index('转告阿岚')
        assert r.get('witness', -1) == line.find(witness)
        assert r['knowledge'] == ([3] if name == 'before' else [])
        assert r['reviews'] == S8['expected'][name] and r['reextracted'] == [2]
        assert r['summaryStale'] and r['restored'] and r['reviewRequired']
    print('PASS ferry', len(rows), 'branches')


def message(**fields):
    return dict(role='user', content=encode(fields, True))


def template(n, probe):
    t = copy.deepcopy(BASE)
    tools = t['text']['format']['schema']['properties']['decision']['anyOf']
    tools.pop(-2)  # only search, plus knowledge for the update fixture
    task = json.loads(t['input'][1]['content'])['task']
    del task['catalog']
    task.update(until=n, goal=f"核实获准材料中的「{probe['word']}」，无依据时说明缺口。")
    task['selection'].update(chapter=f'c{n}', version=f'v{n}')
    task['tools'].pop(0)
    if probe['id'] == 'update':
        tools.append(json.loads(encode(tools[-1]).replace('tool_search', 'tool_knowledge')))
        task['tools'].append(dict(task['tools'][0], name='knowledge'))
    t['input'] = [t['input'][0], message(task=task)]
    return t


def evidence(probe, chapter):
    if probe['id'] == 'missing':
        return None, ''
    if probe['id'] == 'update':
        text = encode(dict(subject='安九', property='拆信', value=probe['line'], observer='林舟'))
        return dict(chapter=chapter, version=f'v{chapter}/{digest(text)}',
                    start=0, end=len(text), source='memory'), text
    text = ('潮' * 300 + ''.join(p['line'] for p in PROBES.values())).ljust(2000, '雨')
    return dict(chapter=chapter, version=f'v{chapter}', start=192, end=639, source='prose'), text[192:639]


def observation(i, pin, quote, query, tool):
    decision = dict(kind='tool', name=tool, args=dict(query=query))
    obs = dict(scanned=[], matches=[], truncated=False)
    if pin:
        assert query in quote
        obs['scanned'].append(dict(pin, units=len(quote), returned=len(quote), digest=digest(quote)))
        obs['matches'].append(dict(pin, ref=f'e{i}'))
    else:
        obs['gap'] = GAP
    written = len(encode(dict(sequence=i, decision=decision, **obs)).encode()) + 1
    if pin:
        obs['matches'][0]['quote'] = quote
    return dict(decision=decision, observation=obs), written


def wire(t, turns, events, ranges, mark):
    items = events.copy()
    for a, b in reversed(ranges):
        scans = items[a-1]['observation']['scanned']
        assert all(x['observation']['scanned'] == scans for x in items[a-1:b])
        items[a-1:b] = [dict(navigationOnly=dict(rule='closed-reads-1', first=a, last=b,
                                                tool='search', scanned=scans, truncated=False))]
    msgs = t['input'].copy()
    msgs.extend(message(event=i, data=e) for i, e in enumerate(items))
    left = turns - len(events)
    msgs.append(message(remaining=dict(tools=left, decisions=left+1, readUnitsPerQuery=4096,
                                       time=10000-len(events))))
    body = dict(t, input=msgs)
    if mark:
        positions = [1]
        ready = 0
        for i, item in enumerate(items):
            if 'observation' in item:
                ready += 1
                if ready in (1, 3, 7):
                    positions.append(i + 2)
        for i in positions:
            part = dict(type='input_text', text=msgs[i]['content'],
                        prompt_cache_breakpoint=dict(mode='explicit'))
            msgs[i] = dict(role='user', content=[part])
        body['prompt_cache_options'] = dict(mode='explicit')
    return encode(body)


def group(key, copies):
    n, turns, pos, name = key
    p = PROBES[name]
    assert [r['sample'] for r in copies] == [0, 1, 2]
    t = template(n, p)
    at, chapter = {'first': (1, 2), 'middle': (turns//2, n//2), 'last': (turns, n-2)}[pos]
    source, text = evidence(p, chapter)
    for row in copies:
        assert len(row['rows']) == turns and row['at'] == at and row.get('source') == source
        assert row['status'] == ('ok' if source else 'noMatch')
        assert row['refs'] == ([f'e{at}'] if source else [])
        assert row['scanned'] == (len(text) if name == 'update' else (n-1)*2000)
        assert min(row['locateUs'], row['readUs']) >= 0
    events, ranges, hashes = [], [], []
    segment = 0
    marked_total = 0
    cap = PLAN['limits']['units']
    near = dict(chapter=n-1, version=f'v{n-1}', start=0, end=2000, source='prose')
    filler = '，'.join(f'客舟第{i}号' for i in range(1, 81)).ljust(2000, '水')
    for i in range(1, turns+1):
        if i == at:
            event, written = observation(i, source, text, p.get('alias', p['word']),
                                         'knowledge' if name == 'update' else 'search')
        else:
            event, written = observation(i, near, filler, f'客舟第{i}号', 'search')
        events.append(event)
        plain = wire(t, turns, events, [], False)
        marked = wire(t, turns, events, [], True)
        marked_total += len(marked)
        bounded = wire(t, turns, events, ranges, True) if ranges else marked
        if len(bounded)*5 >= cap*4:
            best = ranges
            current = []
            for a, b in ((1, min(at-1, i-2)), (at+1, i-2)):
                if b < a:
                    continue
                current.append((a, b))
                candidate = wire(t, turns, events, current, True)
                if len(candidate) < len(bounded):
                    bounded, best = candidate, current.copy()
                if len(bounded)*5 <= cap*3:
                    break
            segment += int(best != ranges)
            ranges = best
        assert len(bounded) <= cap and not any(a <= at <= b for a, b in ranges)
        hashes.append(hashlib.sha256(bounded.encode()).hexdigest())
        expected = [len(plain), len(bounded), len(plain.encode()), len(bounded.encode()),
                    len(text) if i == at else 2000, written, segment]
        for row in copies:
            actual = row['rows'][i-1]
            assert min(actual[:4]) >= 0 and actual[4:] == expected, (key, i, actual, expected)
    assert all(r['signature'] == digest(hashes) for r in copies), key
    plain_total = sum(x[4] for x in copies[0]['rows'])
    actual_total = sum(x[5] for x in copies[0]['rows'])
    if turns >= 20:
        assert segment >= 2
    if segment:
        assert actual_total < plain_total < marked_total
    else:
        assert turns == 5 and name == 'missing' and marked_total == actual_total == plain_total + 1216
    return marked_total


def quantile(values, p=.95):
    return sorted(values)[math.ceil(len(values)*p)-1]


def check_matrix(path):
    groups = defaultdict(list)
    for r in read(path):
        groups[r['chapters'], r['turns'], r['position'], r['probe']].append(r)
    keys = {(n, t, pos, name) for n, t in PLAN['scales'] for pos in PLAN['positions'] for name in PROBES}
    assert set(groups) == keys and len(keys) == 108
    assert PLAN['limits'] == dict(basisUs=5000, catalogUs=2000, buildUs=10000, wireUs=10000, units=16384)
    peaks = [0]*4
    marked = defaultdict(int)
    for key, copies in groups.items():
        marked[key[:2]] += group(key, copies)
        for k, clock in enumerate(CLOCKS):
            warm = [e[k] for r in copies[1:] for e in r['rows']]
            q = quantile(warm)
            assert q <= PLAN['limits'][clock], (key, clock, q)
            peaks[k] = max(peaks[k], q)
    print('max warm group P95 us', dict(zip(CLOCKS, peaks)))
    for n, t in PLAN['scales']:
        traces = [g[0] for key,g in groups.items() if key[:2] == (n,t)]
        rows = [e for tr in traces for e in tr['rows']]
        print(n, t, 'unfolded marked', marked[n,t], 'scanned', sum(tr['scanned'] for tr in traces))
        print(n, t, 'total/peak plain bounded, read, appended',
              *[v for k in [4,5] for v in (sum(e[k] for e in rows), max(e[k] for e in rows))],
              sum(e[8] for e in rows), sum(e[9] for e in rows))
    for samples in ([0], [1,2]):
        rows = [e for g in groups.values() for i in samples for e in g[i]['rows']]
        print('first' if samples==[0] else 'repeat',len(rows),'p50/p95/max us')
        for k, clock in enumerate(CLOCKS):
            values = [e[k] for e in rows]
            print(clock, quantile(values,.5), quantile(values), max(values))
    for n in [100,500,1000]:
        for samples in ([0], [1,2]):
            vals = [r['locateUs'] for key, g in groups.items() if key[0] == n and key[3] != 'update'
                    for i, r in enumerate(g) if i in samples]
            print('prose location us', n, len(vals), quantile(vals,.5), quantile(vals), max(vals))
    print('PASS', len(keys), 'groups', sum(len(r['rows']) for g in groups.values() for r in g), 'frames')


if __name__ == '__main__':
    if not __debug__:
        raise RuntimeError('assertions required')
    check_ferry(Path(sys.argv[2]) if len(sys.argv)>2 else HERE/'ferry.jsonl')
    check_matrix(Path(sys.argv[1]) if len(sys.argv)>1 else HERE/'matrix.jsonl')
