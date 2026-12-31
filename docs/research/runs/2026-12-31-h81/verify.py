"""Reconstruct H8.1 from synthetic material. No Dart imports or network."""
import argparse
import copy
import hashlib
import itertools
import json
import math
from collections import Counter, defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent


def load(name):
    return json.loads((HERE / name).read_text())


def read(path):
    return [json.loads(line) for line in path.read_text().splitlines()]


def encode(value, sort=False):
    return json.dumps(value, ensure_ascii=False, separators=(',', ':'), sort_keys=sort)


def digest(value):
    return hashlib.sha256(encode(value, True).encode()).hexdigest()


def units(text):
    return len(text.encode('utf-16-le')) // 2


def percentile(values, p=.95):
    return sorted(values)[math.ceil(len(values)*p)-1]


PLAN = load('cases.json')
BASE = load('../2026-12-31-h72/template.json')
POLICY = load('../2026-12-31-h7-free-02/free.json')['retrieval']['policy']
FERRY = load('../2026-12-31-h75/cases.json')
LANES = ['direct', 'split']


def author(path):
    rows = read(path)
    assert [r['id'] for r in rows] == [p['id'] for p in PLAN['author']]
    for r, p in zip(rows, PLAN['author']):
        assert all(r[k] == v for k, v in p.items()) and max([0]+r['decisions']) <= 10
        assert sum(r['decisions']) <= 32
    a = {r['id']: r for r in rows}
    for key, source in [('short','prose'), ('belief','fact')]:
        assert (a[key]['source'], a[key]['chapter'], a[key]['matches']) == (source, 2, 1)
    assert a['near']['matches'] == 0 and a['private']['status'] == 'noMatch'
    assert a['correct']['target'] == 2 and a['correct']['newRefs'] == []
    assert a['correct']['oldDraft'] == 'draft_conflict' and a['correct']['decision'] == 'waiting'
    assert a['revoke']['drafts'] == 0 and a['revoke']['reason'] == 'draft_conflict'
    assert dict(a['accept'], id='restart') == a['restart']
    start, end = FERRY['selection']
    original = FERRY['original']
    quote = ('潮'*300 + FERRY['testimony']).ljust(900, '雨')[192:639]
    for key in ['accept','restart','reject']:
        r = a[key]
        assert r['citation'] == dict(chapter=2, id='c2', version='v2', start=192, end=639,
                                     source='prose', digest=digest(quote), ref='lead/e1-1')
        assert r['final'] == digest(original)
        if key == 'reject':
            assert 'accepted' not in r and r['coverage'] == [101,101] and r['revisions'] == 2
        else:
            assert r['accepted'] == digest(original[:start] + FERRY['replacement'] + original[end:])
            assert r['coverage'] == [101,100,101] and r['revisions'] == 3
    print('PASS author', len(rows), 'cases,', sum(sum(r['decisions']) for r in rows), 'decisions')


def probes(n, profile):
    boats = ''.join(f'舟{i:02d}' for i in range(2, 81))
    for i in range(1, 81):
        word = dict(repeat='舟', distinct='证', mixed='舟初改空舟'[(i-2)%5])[profile]
        query = '陈默' if i == 1 else f'{word}{i:02d}'
        if i == 1:
            chapter, content = 2, PLAN['first']
        elif word == '空':
            yield query, None
            continue
        elif word == '舟':
            chapter, content = n-1, boats
        else:
            chapter, content = i+1, f'证{i:02d}，水手{i:02d}在第{i}日目送渔船离港。'
            if word in '初改':
                content += query + PLAN['initial' if word == '初' else 'correction']
        quote = ('潮'*256+content).ljust(2000, '雨')[192:639]
        assert query in quote and units(quote) == 447
        yield query, dict(chapter=chapter, version=f'v{chapter}', start=192, end=639,
                          source='prose', quote=quote)


def events(data, split):
    read = set()
    for query, source in data:
        location = {} if not source else {k:v for k,v in source.items() if k != 'quote'}
        search = dict(kind='tool', name='search', args=dict(query=query))
        if split:
            status = 'ok' if source else 'noMatch'
            yield search, dict(scanned=[dict(location,returned=0)] if source else [],
                               matches=[], truncated=False,
                               gap=f'{status}。仅定位，未回读。未匹配不等于不存在。')
            if not source or location['chapter'] in read:
                continue
            read.add(location['chapter'])
            action = dict(kind='tool', name='read',
                          args={k:v for k,v in location.items() if k != 'source'})
        else:
            action = search
        if source:
            scan = dict(location, units=447, returned=447, digest=digest(source['quote']))
            yield action, dict(scanned=[scan], matches=[source], truncated=False)
        else:
            yield action, dict(scanned=[], matches=[], truncated=False, gap='仅覆盖已读范围，未读到不能证明不存在')


def tape(n, data, split):
    refs, statement, sentence = [], None, ''
    actions = set()
    for i, (action, obs) in enumerate(itertools.islice(events(data, split), 80), 1):
        assert digest(action) not in actions
        actions.add(digest(action))
        if obs['matches']:
            ref = f'e{len(refs)+1}'
            refs.append(ref)
            hit = dict(obs['matches'][0], ref=ref)
            obs['matches'] = [hit]
            if hit['chapter'] not in (2, n-1) and '安九' in hit['quote']:
                statement = ref
                sentence = PLAN['initial' if '初' in hit['quote'] else 'correction']
        cites = refs[:1] + ([statement] if statement else [])
        response = (dict(kind='answer', text='林舟只听船夫提过陈默的名字。'+sentence, refs=cites)
                    if refs else dict(kind='ask', text='已读范围缺少证词。'))
        required = refs.copy() if split else cites
        yield dict(decision=action, observation=obs), required, response


def message(**fields):
    return dict(role='user', content=encode(fields,True))


def template(n, split):
    t = copy.deepcopy(BASE)
    choices = t['text']['format']['schema']['properties']['decision']['anyOf']
    task = json.loads(t['input'][1]['content'])['task']
    del task['catalog']
    task['selection'].update(chapter=f'c{n}', version=f'v{n}')
    task.update(goal=PLAN['goal'], canEdit=False, until=n-1,
                scope=dict(kind='prose', first=1, last=n-1, until=n-1))
    read = task['tools'].pop(0)
    schema = choices.pop(-2)
    if split:
        task['policy'] = POLICY
        task['tools'].append(read)
        choices.append(schema)
    t['input'] = [t['input'][0], message(task=task)]
    return t


def wire(t, raw, ranges, turns):
    projected = raw.copy()
    for a,b in reversed(ranges):
        obs = raw[a-1]['observation']
        assert b <= len(raw)-2 and all(e['observation']['scanned'] == obs['scanned'] for e in raw[a-1:b])
        projected[a-1:b] = [dict(navigationOnly=dict(rule=PLAN['rule'], first=a, last=b, tool='search',
                                                      scanned=obs['scanned'], truncated=False))]
    msgs = t['input'].copy()
    marks = [1]
    groups = 0
    for k, event in enumerate(projected):
        if 'observation' in event:
            groups += 1
            if groups in (1,3,7):
                marks.append(len(msgs))
        msgs.append(message(data=event, event=k))
    left = turns-len(raw)
    msgs.append(message(remaining=dict(tools=left, decisions=left+1, readUnitsPerQuery=4096,
                                       time=10000-len(raw))))
    for i in marks:
        part = dict(type='input_text', text=msgs[i]['content'], prompt_cache_breakpoint=dict(mode='explicit'))
        msgs[i] = dict(role='user',content=[part])
    body = encode(dict(t, input=msgs, prompt_cache_options=dict(mode='explicit')))
    return body, projected, msgs


# Only the boat clip can recur in this fixture. Keep the last occurrence,
# and never replace a split locator or a required quote.
def boat_runs(raw, n):
    positions = [i for i, e in enumerate(raw, 1)
                 if e['observation']['matches'] and e['observation']['matches'][0]['chapter'] == n-1]
    eligible = [i for i in positions[:-1] if i <= len(raw)-2]
    for _, run in itertools.groupby(enumerate(eligible), lambda pair: pair[1]-pair[0]):
        group = [i for _,i in run]
        yield [group[0], group[-1]]


def parts(body, projected, msgs, required):
    # Count the separator with the event. The rest is the envelope,
    # header and remaining allowance. No additive double counting.
    sizes = Counter()
    for e, msg in zip(projected, msgs[2:-1]):
        if 'navigationOnly' in e:
            key = 'navigation'
        else:
            o = e['observation']
            if not o['matches']:
                key = 'locations' if o['scanned'] else 'misses'
            else:
                key = 'required' if o['matches'][0]['ref'] in required else 'other'
        sizes[key] += units(encode(msg))+1
    sizes['fixed'] = units(body)-sum(sizes.values())
    return sizes


def check_lane(key, lane, rows, data):
    n, profile, turns, cap, compress = key
    split = lane == 'split'
    t = template(n, split)
    proofs, raw, ranges = [], [], []
    total = peak = segment = sent = 0
    scan = (n-1)*2000
    for i, (event, required, response) in enumerate(itertools.islice(tape(n,data,split), turns),1):
        raw.append(event)
        best = wire(t, raw, ranges, turns)
        if compress and not split and units(best[0])*5 >= cap*4:
            candidate, chosen = [], ranges
            for group in boat_runs(raw, n):
                candidate.append(group)
                alt = wire(t, raw, candidate, turns)
                if units(alt[0]) < units(best[0]):
                    best, chosen = alt, candidate.copy()
                if units(best[0])*5 <= cap*3:
                    break
            segment += int(ranges != chosen)
            ranges = chosen
        body, projected, messages = best
        visible = {h['ref'] for e in projected if 'observation' in e
                   for h in e['observation']['matches']}
        assert set(response.get('refs', [])) <= set(required) <= visible
        assert '未采用的密信' not in body
        size = units(body)
        overflow = size > cap
        metrics = [size, len(body.encode()), len(required), segment,
                   scan if event['decision']['name'] == 'search' else 0,
                   447 if event['observation']['matches'] else 0]
        for row in rows:
            f = row['frames'][i-1]
            assert len(f) == 8 and all(type(v) is int and v >= 0 for v in f)
            assert f[:6] == metrics, (key, lane, i, f, metrics)
        proofs.append(dict(wire=hashlib.sha256(body.encode()).hexdigest(), required=required,
                           ranges=ranges, response=None if overflow else response))
        if overflow:
            break
        peak = max(peak, size)
        total += size
        sent += 1
    assert overflow or sent == turns
    result = 'inputLimit' if overflow else 'gap' if response['kind'] == 'ask' else 'complete'
    expected = dict(peak=peak, total=total, delivered=sent, proof=digest(proofs),
                    last=proofs[-1], result=result)
    for row in rows:
        assert len(row['frames']) == len(proofs)
        actual = {k:v for k,v in row.items() if k != 'frames'}
        assert actual == expected, (key, lane, actual, expected)
    return parts(body, projected, messages, required)


def controls(traces, data, detail):
    # Size only, including prefixes beyond the first rejection. No responses,
    # dispatch or credit for finishing an over-limit control.
    equal = Counter()
    for (n, profile), inputs in data.items():
        for lane in LANES:
            split = lane == 'split'
            events = [e for e, _, _ in tape(n, inputs, split)]
            for turns in PLAN['turns']:
                header = template(n, split)
                sizes = [units(wire(header, events[:i], [], turns)[0]) for i in range(1, turns+1)]
                if detail:
                    print('uncapped sizes only', n, profile, turns, lane, sum(sizes), max(sizes))
                for cap in PLAN['caps']:
                    case = n, profile, turns, cap
                    a, b = [traces[case+(fold,)][0][lane] for fold in (False, True)]
                    first = next((i for i,x in enumerate(sizes) if x > cap), turns)
                    assert a['delivered'] == first and a['total'] == sum(sizes[:first])
                    assert b['delivered'] >= first
                    if a['proof'] == b['proof']:
                        equal[lane] += 1
                    if split or profile == 'distinct':
                        assert a['proof'] == b['proof'], (case, lane, 'unexpected compression')
                    if b['result'] == 'complete':
                        assert b['total'] <= sum(sizes)
    print('identical proofs across switches', dict(equal))


def matrix(path, detail):
    samples = defaultdict(list)
    traces = defaultdict(list)
    for r in read(path):
        k = r['chapters'], r['profile']
        if 'probes' in r:
            samples[k].append(r)
        else:
            assert type(r['compress']) is bool
            traces[k + (r['turns'], r['cap'], r['compress'])].append(r)
    axes = ([100,1000], ['repeat','distinct','mixed'], [20,80], [8192,16384,32768])
    assert all(PLAN[k] == v for k,v in zip(['chapters','profiles','turns','caps'], axes))
    assert PLAN['samples'] == 3 and PLAN['buildP95Us'] == 10000 and PLAN['lanes'] == LANES
    assert PLAN['rule'] == 'closed-reads-1' and PLAN['mixedCycle'] == list('舟初改空舟')
    assert set(samples) == set(itertools.product(*axes[:2]))
    assert set(traces) == set(itertools.product(*axes, [False,True]))
    data = {}
    for k, batch in samples.items():
        data[k] = list(probes(*k))
        assert [r['sample'] for r in batch] == [0,1,2]
        for r in batch:
            assert r['sources'] == digest(data[k]), ('sources',k)
            assert len(r['probes']) == 80
            for (_,hit), (scan, locate, read_us) in zip(data[k], r['probes']):
                assert scan == 2000*(k[0]-1) and locate >= 0 and read_us >= 0
                if not hit:
                    assert read_us == 0
    totals, counts = Counter(), Counter()
    clocks = defaultdict(list)
    maximum = (0,'')
    for key, batch in traces.items():
        assert [r['sample'] for r in batch] == [0,1,2]
        for lane in LANES:
            rows = [r[lane] for r in batch]
            costs = check_lane(key, lane, rows, data[key[:2]])
            hot = [f[-2] for r in rows[1:] for f in r['frames']]
            p95 = percentile(hot)
            assert p95 <= PLAN['buildP95Us'], (key, lane, 'P95', p95)
            maximum = max(maximum,(p95, str((key,lane))))
            for sample, r in enumerate(rows):
                clocks['first' if sample == 0 else 'warm'].extend(r['frames'])
                totals['sent'] += r['delivered']
                totals['frames'] += len(r['frames'])
            result = rows[0]
            counts[lane, key[-1], result['result']] += 1
            if detail:
                print(*key, lane, result['result'], result['delivered'], 'last',
                      result['frames'][-1][0], dict(costs), 'P95', p95)
    assert totals['frames']-totals['sent'] == 3*sum(v for k,v in counts.items() if k[2]=='inputLimit')
    controls(traces, data, detail)
    print('PASS', len(traces), 'configurations,', 3*len(traces), 'pairs,', dict(totals))
    print('outcomes per configuration', dict(counts))
    print('max warm group P95 us', maximum)
    for k, values in clocks.items():
        for index, label in [(-2,'build'), (-1,'check')]:
            times = [f[index] for f in values]
            print(k, len(times), label, 'us p50/p95/max', percentile(times,.5),
                  percentile(times), max(times))
    for n in axes[0]:
        hot = [p for (chapters,_),batch in samples.items() if n == chapters for r in batch[1:] for p in r['probes']]
        print(n,'warm locate/read us p95',percentile([p[1] for p in hot]),percentile([p[2] for p in hot if p[2]]))


if __name__ == '__main__':
    if not __debug__:
        raise RuntimeError('assertions required')
    parser = argparse.ArgumentParser()
    parser.add_argument('matrix', type=Path, nargs='?', default=HERE/'matrix.jsonl')
    parser.add_argument('author', type=Path, nargs='?', default=HERE/'author.jsonl')
    parser.add_argument('--detail', action='store_true')
    args = parser.parse_args()
    author(args.author)
    matrix(args.matrix, args.detail)
