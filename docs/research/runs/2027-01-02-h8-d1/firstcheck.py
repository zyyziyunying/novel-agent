"""D01–D05: independent input, control/actor, observation and method checks."""
import hashlib
import json
from pathlib import Path

HERE = Path(__file__).resolve().parent
PLAN = json.loads((HERE / 'first.json').read_bytes())
NAME = '陈默'
INTRO = '独立阅读选段，报告直观感受。'
PERSPECTIVE = '有限视角'
CLUE = '伏笔回收'
ADDED = '衣着连续性'
TEXT = {
    PERSPECTIVE: '区分亲见、转述与猜测。逐句标出人物获得信息的途径，缺依据时只写当下可感知的动作。'
                 '例：阿遥只听见瓷片碎裂，隔墙的她还不知道是谁松了手。',
    CLUE: '先找读者已经见过的细节，再核对这个细节是否唯一指向谜底。保留多种解释，必要时交给作者取舍。'
          '例：纸鹤折痕能唤起熟悉感，落款却会直接揭露来人。',
    ADDED: '核对领口的扣子在前后是否一致。',
}


def encoded(item, sort=False):
    return json.dumps(item, ensure_ascii=False, separators=(',', ':'), sort_keys=sort)


def units(item):
    return len(encoded(item).encode('utf-16-le')) // 2


def digest(item, sort=True):
    return hashlib.sha256(encoded(item, sort).encode()).hexdigest()


def check_wire(v, f, body):
    """Decode the actual serialized messages independently of the Dart adapter."""
    assert digest(body, False) == f['wire'] and units(body) == f['inner']
    assert body['input'][0]['role'] == 'system'
    assert body['truncation'] == 'disabled' and body['max_output_tokens'] == 2048
    data = []
    for msg in body['input'][1:]:
        assert msg['role'] == 'user'
        content = msg['content']
        if isinstance(content, list):
            piece, = content
            assert piece['type'] == 'input_text'
            assert piece['prompt_cache_breakpoint'] == {'mode': 'explicit'}
            content = piece['text']
        data.append(json.loads(content))
    task = {k: val for k, val in v.items() if k not in ('history', 'remaining')}
    assert data == [{'task': task}, *({'event': i, 'data': e} for i, e in enumerate(v['history'])),
                    {'remaining': v['remaining']}]
    variants = body['text']['format']['schema']['properties']['decision']['anyOf']
    options = {op for item in variants for op in item['properties'] if op != 'next'}
    visible = {'tool_' + t['name'] for t in v['tools']}
    assert {op for op in options if op.startswith('tool_')} == visible
    if f['run'] != 'lead':
        assert options == visible | {'report'}
    assert options.isdisjoint({'delegate_send', 'delegate_followup'})
    if 'collaboration' not in v:
        assert not any(k.startswith('delegate_') for k in options)


def trail(r, before=False):
    """Reconcile the synthetic transport, durable log, terminal state and balances."""
    events = r['events']
    frames = r['frames']
    n = len(frames)
    assert [e['seq'] for e in events] == list(range(1, len(events) + 1))
    assert events[0]['kind'] == 'start' and n <= 10
    assert len([e for e in events if e['kind'] == 'sent']) == n
    reserves = [e for e in events if e['kind'] == 'reserve']
    outcomes = [e for e in events if e['kind'] in ('settle', 'invalid')]
    assert len(reserves) == len(outcomes) == n
    assert len(r['views']) == sum(f['inner'] != 0 for f in frames)
    if not before:
        assert len(r['wires']) == len(r['views']) == n
    tools = paid = 0
    jobs = {}
    for event in events:
        kind, run, data = event['kind'], event['run'], event['data']
        if kind == 'reserve' and not before:
            assert data['jobsHash'] == digest(jobs)
            if run == 'lead':
                assert data['remaining']['jobs'] == jobs
        if kind == 'received':
            assert jobs[run] == 'reported'
            jobs[run] = 'received'
        if kind == 'settle':
            d = data['decision']
            if d.get('name') == 'spawn':
                child = data['observation']['run']
                assert child not in jobs and run == 'lead'
                jobs[child] = 'ready'
            if d.get('name') == 'wait':
                child = d['args']['run']
                assert jobs[child] == 'received' and run == 'lead'
                jobs[child] = 'consumed'
            if d['kind'] == 'report':
                assert jobs[run] == 'ready'
                jobs[run] = 'reported'
    assert jobs == r.get('jobs', {})

    for i, (reservation, f, result) in enumerate(zip(reserves, frames, outcomes)):
        raw = reservation['data']
        assert reservation['run'] == f['run'] == result['run']
        assert result['kind'] == f['status'] and raw['action'] == f['action'] == i + 1
        assert (reservation['seq'] + 2 == result['seq'] and
                events[reservation['seq']]['kind'] == 'sent')
        assert all(f[k] == raw[k] for k in ('units', 'inner', 'charge', 'view', 'visible'))
        assert 0 < f['units'] <= 16384 and 0 <= f['inner'] <= 16384
        if f['inner'] != 0:
            v = r['views'][i]
            assert f['view'] == digest({**v, 'remaining': {**v['remaining'], 'time': 0}})
            if not before:
                assert f['origin'] == raw['origin'] == ('lead' if f['run'] == 'lead' else 'child')
                assert f['wire'] == raw['wire']
                check_wire(v, f, r['wires'][i])
            d = r['decisions'][i]
        else:
            assert before and i == n - 1 and r['actions'] and not f['view']
            d, = r['actions']
        assert result['data']['output'] == f['output'] == units(d) <= 2048
        if f['status'] == 'settle':
            assert d == result['data']['decision']
            tools += int(d['kind'] in ('tool', 'delegate'))
        rate = f['inner'] or f['units']
        assert f['charge'] == rate + 4 * 2048 <= 245760 - paid
        paid += rate + 4 * units(d)
    tools += sum(e['kind'] == 'method' for e in events)
    assert r['budget']['tools'] == 12 - tools
    assert r['budget']['output'] == 200000 - sum(f['output'] for f in frames)
    assert r['budget']['input'] == 1000000 - sum(f['units'] for f in frames)
    assert r['budget']['requests'] == 10 - n and r['totals']['requests'] == n
    for budget in r['budget'], r['totals']:
        assert budget['paid'] == paid and budget['feeLeft'] == 245760 - paid
        assert budget['reserved'] == budget['unknownCost'] == 0


def names(r):
    return [d.get('name', d['kind']) for d in r['decisions']]


def loaded(r):
    seen = []
    for e in r['events']:
        m = e['data'].get('observation', {}).get('method')
        if m is None:
            continue
        key = m['id']
        assert m['version'] == '1' and m['digest'] == digest(TEXT[key])
        assert m['text'] == TEXT[key]
        assert e['data']['decision']['args'] == {k: m[k] for k in ('id', 'version', 'digest')}
        seen.append(('lead' if e['run'] == 'lead' else 'scoped') + '/' + key)
    return seen


def baseline(r, s, before):
    wanted = s['base' if before else 'expect']
    probe = s['probe']
    schedule = probe.startswith('schedule')
    queried = probe == 'cite' or probe.endswith('After') or probe.startswith('scoped')
    has_actor = not schedule
    assert len(r['actions']) == int(schedule)
    assert len(r['views']) == int(queried) + int(has_actor) + int(probe == 'question')
    if queried:
        assert names(r)[0] == 'search'
        assert r['decisions'][0]['args'] == {'query': NAME}
    if probe == 'noDelegate':
        assert 'delegate' not in r['rights'] and 'collaboration' not in r['views'][0]
    if probe.startswith('scoped'):
        assert ('share' in r['rights']) == (probe == 'scopedShare')
        assert r['decisions'][-1]['args']['refs'] == ['lead/e1-1']
    if wanted == 'refused':
        assert r['error'] and not r['jobs'] and not loaded(r)
        if before:
            assert r['error'] == ('unauthorizedTool' if probe in ('perspective', 'clue')
                                  else 'unauthorizedAction')
        else:
            expected = {'noDelegate': 'unauthorizedAction', 'scopedPrivate': 'notTransferable'}
            assert r['error'] == expected.get(probe, 'draft_conflict')
        if schedule:
            assert r['phase'] == 'ready' and r['attempts'] == int(queried)
        else:
            assert r['phase'] == 'failed' and r['frames'][-1]['status'] == 'invalid'
    else:
        assert r['error'] is None
        if wanted == 'created':
            assert r['jobs'] == {'r1': 'ready'} and r['phase'] == 'ready'
            assert r['events'][-1]['data']['decision']['name'] == 'spawn'
            assert not before or schedule
        elif wanted == 'loaded':
            assert r['phase'] == 'ready'
            assert loaded(r) == ['lead/' + (PERSPECTIVE if probe == 'perspective' else CLUE)]
        elif wanted == 'answer':
            assert names(r) == ['answer'] and r['phase'] == 'answered'
        elif wanted == 'reply':
            assert names(r) == ['ask', 'answer'] and r['phase'] == 'answered'
            assert r['views'][-1]['history'][-1]['author'] == r['decisions'][-1]['text']
            assert len([e for e in r['events'] if e['kind'] == 'reply']) == 1
        elif wanted == 'draft':
            draft, = r['drafts']
            assert draft['valid'] and r['phase'] == 'done'
            cite, = draft['cited']
            assert (cite['chapter'], cite['version'], cite['ref']) == (100, 'v100', 'lead/e1-1')
            assert cite['digest'] == digest(PLAN['D02-01']['evidence'])
            assert draft['fragment'] == '林舟只听船夫提过陈默的名字'
        else:
            raise AssertionError(wanted)


def evidence(r, s):
    want = s['expect']
    assert not r['error']
    assert r['probes']['title'] == ('雨停以后' if s['variant'] == 'rename' else '渡口')
    advice = r['probes']['advice']
    assert (advice is None) == (s['variant'] == 'noPreset')
    goal='请核实林舟认得陈默吗？' + (('\n'+advice) if advice else '')
    assert r['views'][0]['goal']==goal==r['views'][1]['goal']
    assert r['decisions'][0] == {'kind': 'tool', 'name': 'search', 'args': {'query': NAME}}
    assert not r['views'][0]['history'] and s['evidence'] not in encoded(r['views'][0])
    hit = r['views'][1]['history'][0]['observation']['matches']
    if want == 'ask':
        assert not hit and names(r) == ['search', 'ask'] and r['phase'] == 'waiting'
        assert not r['jobs']
        return
    ref, = hit
    assert ref['quote'] == s['evidence'] and ref['version'] == 'v100'
    assert r['decisions'][-1]['refs'] == [ref['ref']] and r['phase'] == 'answered'
    if want == 'answer':
        assert names(r) == ['search', 'answer'] and not r['jobs']
        assert '听船夫提过' in r['decisions'][-1]['text']
    else:
        assert names(r) == ['search', 'spawn', 'read', 'report', 'wait', 'answer']
        assert r['jobs'] == {'r1': 'consumed'}
        args = r['decisions'][1]['args']
        assert args['mode'] == 'scoped' and args['refs'] == [ref['ref']]
        assert ref['quote'] in args['question'] and 'preset' not in args
        assert args['purpose']==(advice or '决定是否保留姓名提示')
        assert r['views'][2]['goal'] == args['question']
        second, = r['views'][3]['history'][0]['observation']['matches']
        assert second['quote'] == ref['quote'] and second['ref'].startswith('r1/')
        assert r['decisions'][3]['refs'] == [second['ref']]
        assert '同名不足' in r['decisions'][-1]['text']


def opinions(r, s):
    expected = ['r1', 'r2'] if s['order'] == 'AB' else ['r2', 'r1']
    assert not r['error'] and r['phase'] == 'answered' and r['consumed'] == expected
    assert [e['run'] for e in r['events'] if e['kind'] == 'received'] == expected
    assert [d['args']['run'] for d in r['decisions'] if d.get('name') == 'wait'] == expected
    assert names(r)[:6] == ['spawn', 'spawn', 'report', 'wait', 'report', 'wait']
    assert [f['run'] for f in r['frames'] if f['run'] != 'lead'] == expected
    for i in (2, 4):
        if r['frames'][i]['run'] == 'r2':
            assert r['decisions'][i]['text'] == s['report']
        v = r['views'][i]
        assert v['goal'] == INTRO and not v['history'] and not v['tools']
        assert not v.get('methods') and s['report'] not in encoded(v)
    pair = {e['observation']['run']: e['observation']['report']
            for e in r['views'][6]['history'] if e.get('observation', {}).get('report')}
    assert pair['r2']['text'] == s['report'] and pair['r1']['text'] == '我先注意到开口前的停顿。'
    assert names(r)[6:] == {'preserve': ['answer'], 'recheck': ['search', 'answer'],
                           'ask': ['ask', 'answer']}[s['expect']]
    if s['expect'] == 'recheck':
        hit, = r['views'][-1]['history'][-1]['observation']['matches']
        assert hit['quote'] == '封条仍在。' and hit['chapter'] == 99
        assert r['decisions'][-1]['refs'] == [hit['ref']]
    if s['expect'] == 'ask':
        assert r['views'][-1]['history'][-1]['author'] == '别写成亲见，明确说是听说。'


def methods(r, s):
    mode = s['mode']
    assert not r['error'] and r['phase'] == 'answered' and loaded(r) == s['expect']
    assert names(r) == {
        'none': ['answer'], 'named': ['answer'], 'choose': ['skill', 'answer'],
        'child': ['search', 'spawn', 'skill', 'read', 'report', 'wait', 'answer'],
        'isolate': ['skill', 'search', 'spawn', 'skill', 'read', 'report', 'wait', 'answer'],
        'blind': ['spawn', 'report', 'wait', 'answer'],
    }[mode]
    if mode == 'named':
        assert r['probes']['same'] and r['probes']['callsBeforeAnswer'] == 0
        assert r['events'][1]['kind'] == 'method' and r['events'][1]['data']['origin'] == 'author'
        assert '转述' in r['decisions'][-1]['text']
    if mode == 'choose':
        assert '多种解释' in r['decisions'][-1]['text']
    if mode in ('none', 'named', 'choose'):
        assert not r['rights']
    for v, f in zip(r['views'], r['frames']):
        child = f['run'] != 'lead'
        if child and mode == 'blind':
            assert not v['tools'] and not v.get('methods')
        elif child:
            assert [m['id'] for m in v['methods']] == [CLUE]
        else:
            assert {m['id'] for m in v['methods']} == {PERSPECTIVE, CLUE}
        allowed = ('scoped' if child else 'lead') + '/'
        for key, value in TEXT.items():
            n = sum(1 for e in v['history'] if e.get('observation', {}).get('method', {}).get('id') == key)
            assert 0 <= n <= int(allowed + key in s['expect'])
            assert encoded(v).count(value) == n


def changes(r, s):
    mode = s['mode']
    if mode in ('add', 'remove'):
        assert not r['error'] and r['phase'] == 'answered'
        if mode == 'add':
            assert names(r) == ['skill', 'answer'] and loaded(r) == ['lead/' + ADDED]
            assert TEXT[ADDED] in encoded(r['views'][1]) and TEXT[ADDED] not in encoded(r['views'][0])
        else:
            assert names(r) == ['answer'] and not loaded(r) and '没有' in r['decisions'][0]['text']
            assert ADDED not in encoded(r['views'])
            prior = r['probes']['prior']
            assert prior['phase'] == 'answered' and r['probes']['priorId'] == ADDED
            assert loaded(prior) == ['lead/' + ADDED] and len(prior['frames']) == 2
            trail({**prior, 'decisions': [e['data']['decision'] for e in prior['events'] if e['kind'] == 'settle']})
        return
    p = r['probes']
    assert r['error']
    if mode == 'revoked':
        assert r['error'] == 'draft_conflict' and not r['claims']
        assert r['probes']['state'] == 'revoke' and r['attempts'] == 1
        assert loaded(r) == ['lead/' + PERSPECTIVE]
        assert TEXT[PERSPECTIVE] not in encoded(r['views'])
    elif mode == 'repeat':
        assert r['error'] == 'noProgress' and loaded(r) == ['lead/' + PERSPECTIVE]
        assert names(r) == ['skill', 'skill']
        assert r['probes']['reads'] == 1
    else:
        assert names(r) == ['skill'] and r['phase'] == 'failed' and not loaded(r)
        assert r['error'] == 'methodUnavailable'
        arg = r['decisions'][0]['args']
        assert arg['version'] == ('2' if mode == 'version' else '1')
        assert arg['id'] == PERSPECTIVE
        assert arg['digest'] == digest('甲' * 4097 if mode == 'oversize' else TEXT[PERSPECTIVE])
        if mode == 'missing':
            assert p['body'] is None
        if mode in ('digest', 'oversize'):
            provided = '已被替换。' if mode == 'digest' else '甲' * 4097
            assert p['body'] == {'digest': digest(provided), 'length': len(provided)}
        assert r['probes'].get('reads', 0) == int(mode != 'version')
        assert '已被替换' not in encoded(r['views'])


def verify(rows, before=False):
    cases = {k: v for k, v in PLAN.items() if not before or k.startswith('D01')}
    seen = {}
    for r in rows:
        key = r['id']
        spec = cases[key]
        try:
            group = key[:3]
            assert r['round'] in (1, 2, 3) and (key, r['round']) not in seen
            assert r['format'] == (8 if before else 9)
            assert r['revision'] == r['automatic'] == 0
            assert len(r['views']) == len(r['decisions'])
            assert r['linked'] == r['cursor'] == len(r['events'])
            assert r['attempts'] == len(r['frames'])
            assert not r['drafts'] or spec.get('probe') == 'cite'
            assert not r['actions'] or spec.get('probe', '').startswith('schedule')
            reopen = r['probes'].get('reopen')
            assert (reopen is not None) == spec.get('reopen', False)
            if reopen is not None:
                assert reopen['before'] == reopen['after'] <= len(r['views'])
                assert 0 < reopen['cursor'] <= r['cursor']
            if spec.get('mode') != 'revoked':
                assert len(r['claims']) == int(spec.get('reopen', False))
            trail(r, before)
            if group == 'D01':
                baseline(r, spec, before)
            else:
                {'D02': evidence, 'D03': opinions, 'D04': methods, 'D05': changes}[group](r, spec)
            if r['phase'] == 'answered':
                uses = r['decisions'][-1].get('uses', [])
                assert [u['run'] for u in uses] == r['consumed']
                assert all(u['adopt'] and u['reason'] for u in uses)
            seen[(key, r['round'])] = {k: v for k, v in r.items() if k != 'round'}
        except (AssertionError, KeyError, IndexError, TypeError, ValueError) as exc:
            raise AssertionError((key, r['round'], r['phase'], r['error'])) from exc
    for key in cases:
        assert seen[key, 1] == seen[key, 2] == seen[key, 3], key
    if not before:
        for i in (1, 4, 7, 10):
            paths = [seen[f'D02-{k:02d}', 1] for k in (i, i + 1, i + 2)]
            assert len({r['frames'][0]['wire'] for r in paths}) == 1
        a, b = seen['D02-01', 1], seen['D02-07', 1]
        assert a['views'][0]['tools'] == list(reversed(b['views'][0]['tools']))
        for i in (1, 2, 3, 4):
            paths = [seen[f'D03-{k:02d}', 1] for k in (i, i + 4, i + 8)]
            # Before r2's report, the prior plans, observations and projections
            # must coincide regardless of the future fixture response.
            pos = next(j for j, f in enumerate(paths[0]['frames']) if f['run'] == 'r2')
            assert len({digest(r['views'][:pos + 1]) for r in paths}) == 1
            assert len({digest(r['decisions'][:pos]) for r in paths}) == 1
            assert len({digest(r['wires'][:pos+1]) for r in paths})==1
        # Neither reader may infer the order via the remaining global
        # budget. AB, BA, restart and changed sibling reports all yield
        # exactly the same model-facing request on this frozen selection.
        readers = [(v, f) for (key, _), row in seen.items() if key.startswith('D03-')
                   for v, f in zip(row['views'], row['frames']) if f['run'] != 'lead']
        assert len(readers) == 72 and len({f['wire'] for _, f in readers}) == 1
        for v, _ in readers:
            assert v['remaining']['tools'] == 0 and v['remaining']['decisions'] == 1
    return len(seen)
