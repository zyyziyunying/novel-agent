"""D10–12 oracle. Reconstruct charges, legal turns and interrupted prefixes."""
import hashlib
import json
from pathlib import Path

if not __debug__:
    raise RuntimeError('Enable assertions to verify the journal')

PLAN = json.loads(Path(__file__).with_name('third.json').read_bytes())
START, MAX, OUT = 1000, 245760, 2048
BUSY, CONFLICT = 'checkpoint_busy', 'draft_conflict'
STORY = ['skill', 'search', 'spawn', 'read', 'report', 'wait', 'ask', 'replace']
BLIND = ['spawn', 'report', 'wait', 'answer']
QUOTE = '陈默这个名字，林舟只听船夫提过。'
ANSWER = '只写听说。'


def encode(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(',', ':'))


def digest(value):
    return hashlib.sha256(encode(value).encode()).hexdigest()


def units(value):
    return len(encode(value).encode('utf-16-le')) // 2


def _journal(end, calls, probe, prior=0, charged=0, missed=False):
    # This reducer works on the public audit only. It does not share the
    # implementation's dispatcher, reducer, clocks or snapshot serialization.
    events, frames = end['events'], end['frames']
    assert events[0]['kind'] == 'start' and events[0]['at'] == START
    head = events[0]['data']
    limit = min(10, 32-prior)
    assert head['limit'] == limit and head['until'] == START + 86400000
    size = 8192 if probe == 'input' else 16384
    assert head['windowLimit'] == size
    cap = 24000 if probe == 'fee' else MAX
    tools = int(probe[-1]) if probe.startswith('tools') else 12
    assert end['attempts'] == len(frames) <= limit
    assert end['cursor'] == len(events) >= end['linked'] >= 1
    input_units = output = paid = settled = count = active = paused = 0
    t, phase, next_run = START, 'ready', 'lead'
    jobs, refs, consumed = {}, [], []
    hold = report = None
    sent = blind = False
    for i, e in enumerate(events, 1):
        kind, run, at, d = e['kind'], e['run'], e['at'], e['data']
        assert e['seq'] == i and at >= t and run in ('lead', 'r1')
        if phase == 'waiting':
            paused += at-t
        else:
            active += at-t
        t = at
        if kind == 'start':
            assert i == 1 and run == 'lead'
        elif kind == 'reserve':
            assert run == next_run and phase == 'ready' and not sent and not hold
            assert d['jobsHash'] == digest(jobs) and d['at'] == at
            assert 0 < d['inner'] <= size and 0 < d['units'] <= 16384
            assert d['origin'] == ('lead' if run == 'lead' else 'child')
            assert d['charge'] == d['inner'] + 4*OUT and paid + charged + d['charge'] <= cap
            assert d['action'] == settled + 1 <= limit
            reader = blind and run == 'r1'
            assert d['remaining']['tools'] == (0 if reader else tools)
            assert d['remaining']['decisions'] == (1 if reader else limit-settled)
            assert at < d['until'] <= min(at+60000, START+86400000)
            hold = d
        elif kind == 'release':
            assert hold and not sent and run == next_run
            hold = None
        elif kind == 'sent':
            assert hold and not sent and run == next_run and at < hold['until']
            sent = True
            if missed and i == len(events):
                continue
            call = calls[count]
            assert call['wire'] == hold['wire'] and call['units'] == hold['inner']
            assert call['child'] == (run == 'r1')
            v = call['view']
            assert digest({**v, 'remaining': {**v['remaining'], 'time': 0}}) == hold['view']
            if run == 'lead' and probe not in ('input', 'goal'):
                assert v['remaining']['jobs'] == jobs
            if run == 'r1':
                assert not v['canEdit'] and 'collaboration' not in v
                if v['goal'] == '独立阅读选段，报告直观感受。':
                    assert not v['history'] and not v['tools'] and QUOTE not in encode(v)
                else:
                    assert v['goal'] == '林舟从什么渠道知道姓名？'
                    assert v['catalog'] == [dict(chapter=2, start=0, end=16, version='v2')]
            count += 1
        elif kind in ('settle', 'invalid'):
            assert hold and sent and run == next_run and at < hold['until']
            frame, call = frames[settled], calls[count-1]
            assert frame['run'] == run and frame['status'] == kind
            assert d['output'] == call['out'] == frame['output'] <= OUT
            for k in set(frame)-{'output','status','run'}:
                assert frame[k] == hold[k]
            input_units += hold['units']
            paid += call['units'] + 4*call['out']
            output += call['out']
            hold, sent = None, False
            settled += 1
            if kind == 'invalid':
                phase = 'failed'
                continue
            action = d['decision']
            name = action.get('name', action['kind'])
            assert units(action) == call['out'] and name == call['action']
            if name in ('skill','search','spawn','read','wait'):
                tools -= 1
                assert tools >= 0 and 'observation' in d
            if name == 'skill':
                m = d['observation']['method']
                assert m['id'] == '有限视角' and m['digest'] == digest(m['text'])
                assert action['args'] == {k: m[k] for k in ('id','version','digest')}
            elif name in ('search','read'):
                hit, = d['observation']['matches']
                assert hit['chapter'] == 2 and hit['version'] == 'v2'
                assert hit['ref'] == f'{run}/e{settled}-1'
                assert hit['digest'] == digest(QUOTE)
                refs.append(hit['ref'])
            elif name == 'spawn':
                assert not jobs and run == 'lead' and d['observation']['run'] == 'r1'
                assert action['args']['refs'] == refs
                assert action['args']['mode'] == ('scoped' if refs else 'fresh')
                blind = not refs
                jobs['r1'], next_run = 'ready', 'r1'
            elif name == 'report':
                assert run == 'r1' and jobs == {'r1':'ready'}
                assert action['refs'] == refs[1:] and not action['counterRefs'] and not action['gaps']
                jobs['r1'], report, next_run = 'reported', action, 'lead'
            elif name == 'wait':
                assert jobs == {'r1':'received'} and action['args']['run'] == 'r1'
                assert d['observation']['report'] == report and not consumed
                consumed.append('r1')
                jobs['r1'] = 'consumed'
            elif name == 'ask':
                phase = 'waiting'
            else:
                assert name in ('answer','replace') and run == 'lead'
                assert action['refs'] == (refs[:1] if name == 'replace' else [])
                assert action.get('uses', []) == [
                    dict(run=r, adopt=True, reason='和原句相符') for r in consumed]
                if name == 'replace':
                    assert action['text'] == '林舟说，他只听船夫提过陈默的名字'
                phase = 'done' if name == 'replace' else 'answered'
        elif kind == 'received':
            assert jobs == {'r1':'reported'} and run == 'r1' and not hold
            jobs['r1'] = 'received'
        elif kind == 'reply':
            assert phase == 'waiting' and d['author'] == ANSWER and run == 'lead'
            phase = 'ready'
        elif kind == 'cancelChild':
            assert jobs == {'r1':'ready'} and run == 'r1'
            jobs['r1'], next_run = 'cancelled', 'lead'
        else:
            assert kind == 'late' and sent and i == len(events)
            assert d['output'] == calls[-1]['out']
    assert count == len(calls) and settled == len(frames)
    assert end['jobs'] == jobs and end['refs'] == refs and end['consumed'] == consumed
    assert end['next'] == next_run
    assert end['phase'] == ('unknown' if sent else phase)
    assert end['drafts'] == int(phase == 'done')
    if probe == 'lateBranch':
        assert active == 55017
        active = 17
    held = hold['units']+OUT if hold else 0
    cost = hold['charge'] if hold else 0
    unknown = cost if sent else 0
    reserve = cost-unknown
    assert end['budget'] == dict(
        requests=limit-settled-int(bool(hold)), input=1000000-input_units-(held-OUT if hold else 0),
        output=200000-output-OUT*int(bool(hold)), tools=tools, held=held,
        unknown=int(sent), paid=paid, activeMs=active, waitMs=paused,
        reserved=reserve, unknownCost=unknown, feeLeft=cap-paid-cost)
    return dict(activeMs=active, waitMs=paused, paid=paid+charged, reserved=reserve,
                unknownCost=unknown, feeLeft=cap-paid-cost-charged,
                requests=prior+settled+int(bool(hold)))


def _budget(row, item, actions):
    p, goal = item['probe'], item['expected']
    o, end = row['obs'], row['end']
    if p == 'goal':
        assert actions == (['ask']*9 + ['answer'])*3 + ['ask','answer']
        assert o['error'] == 'request_limit' and end['phase'] == 'answered'
        assert len(o['prior']) == 3 and end['totals']['requests'] == 32
    elif p == 'parallel':
        assert o['error'] == BUSY and o['sent'] == o['denied']
        assert o['sent']['totals']['requests'] == 1 and o['sent']['totals']['unknownCost'] > 0
        assert actions == BLIND and end['phase'] == 'answered'
    elif p == 'input':
        assert o['error'] == 'inputLimit' and 0 < len(actions) < 6 and set(actions) == {'ask'}
        assert end['phase'] == 'ready'
    elif p == 'output':
        assert o['error'] == 'outputLimit' and o['blocked'] == end['phase'] == 'unknown'
        assert actions == ['ask'] and row['calls'][0]['out'] > OUT
    elif p == 'repeat':
        assert o['error'] == 'noProgress' and actions == ['search']*2
        assert end['phase'] == 'failed' and len(end['refs']) == 1
    else:
        start = o['before']
        n = start['calls']
        left = max(item.get('left',10), 2 if p == 'inbox' else 1)
        assert start['budget']['requests'] == left
        assert _journal(start, row['calls'][:n], p) == start['totals']
        pending = p == 'inbox'
        assert start['jobs'] == ({'r1':'received'} if pending else {})
        prefix = ['ask']*(10-left-2*pending)
        assert actions[:n] == prefix + BLIND[:2*pending]
        if goal == 'guard':
            assert o['error'] == 'finishReserve'
            assert not end['consumed'] and end['jobs'] == start['jobs']
            assert actions[n:] == ['search' if pending else 'spawn'] and end['phase'] == 'failed'
        else:
            assert goal == end['phase'] == 'answered' and actions == prefix + BLIND
            assert end['consumed'] == ['r1']


def _snapshot_totals(row):
    """Prefix accounting independently covers the unlinked crash window."""
    item = PLAN[row['id']]
    end, obs = row['end'], row['obs']
    p = item['probe']
    for label, snap in obs.items():
        if not isinstance(snap,dict) or 'totals' not in snap:
            continue
        prefix = end['events'][:snap['cursor']]
        assert 0 < len(prefix) == snap['cursor']
        if 'events' in snap:
            assert prefix == snap['events']
        paid = attempts = 0
        reserve = unknown = inner = 0
        for e in prefix:
            k, d = e['kind'], e['data']
            if k == 'reserve':
                inner = d['inner']
                reserve = inner + OUT * 4
            if k == 'release':
                reserve = 0
            if k == 'sent':
                unknown, reserve = reserve, 0
            if k in ('settle','invalid'):
                paid += inner + d['output'] * 4
                attempts += 1
                unknown = 0
        assert attempts == snap['attempts']
        elapsed = waiting = 0
        if label in ('opened','resumed'):
            if p == 'active':
                elapsed = item['elapsed']
            if p == 'life':
                waiting = item['elapsed']
            if p == 'wait2h':
                waiting = 7200000
        if label == 'closed':
            elapsed = 17
        cap = 24000 if p == 'fee' else MAX
        assert snap['totals'] == dict(
            activeMs=elapsed, waitMs=waiting, paid=paid, requests=attempts + int(bool(unknown + reserve)),
            reserved=reserve, unknownCost=unknown, feeLeft=cap - paid - reserve - unknown)


def _clocks(row, item, actions):
    o, end = row['obs'], row['end']
    p, expected = item['probe'], item['expected']
    totals = end['totals']
    if p == 'call':
        assert totals['activeMs'] == item['elapsed'] and totals['waitMs'] == 0
        if expected == 'unknown':
            assert o == dict(error='expired',blocked='unknown')
            assert end['phase'] == end['blocked'] == 'unknown' and not end['owner']
            assert actions == STORY[:4] and end['jobs'] == {'r1':'ready'}
            return
    elif p.startswith('late'):
        assert o['error'] == CONFLICT and o['blocked'] == 'unknown'
        assert o['closed']['totals']['activeMs'] == 17
        assert totals['unknownCost'] == o['closed']['totals']['unknownCost'] > 0
        assert totals['activeMs'] == (17 if p == 'lateBranch' else 55017)
        assert actions == BLIND[:2] and end['phase'] == 'unknown'
        assert end['events'][-1]['kind'] == 'late' and end['events'][-1]['at'] == START+55017
        assert end['jobs'] == {'r1':'ready' if p == 'lateBranch' else 'cancelled'}
        return
    else:
        waiting = p in ('life','wait2h')
        first = o['before']
        assert first['owner'] and first['generation'] == 0
        assert first['phase'] == ('waiting' if waiting else 'ready')
        assert first['jobs']['r1'] == ('consumed' if waiting else 'received')
        if p in ('boot','rollback','clock','active','life','wait2h'):
            assert not o['opened']['owner']
            delta = 7200000 if p == 'wait2h' else item.get('elapsed',0)
            assert o['when'] == START+delta-int(p=='rollback')
            assert totals['waitMs'] == (delta if waiting else 0)
            assert totals['activeMs'] == (0 if waiting else delta)
        if expected in ('expired','blocked'):
            err = 'expired' if expected == 'expired' else CONFLICT
            assert o['blocked'] == o['error'] == end['blocked'] == err
            assert not end['owner'] and end['generation'] == 0
            if expected == 'blocked':
                assert o['enabled'] == (p == 'epoch')
            assert actions == STORY[:first['calls']] and first['calls'] == end['calls']
            return
        if p == 'gap':
            assert row['beforeDamage'] and o['status'] == o['error'] == 'checkpoint_conflict'
            assert actions == STORY[:5]
            return
        if p == 'snapshot':
            assert o['requested'] and o['rebuilt'] and not end['rebuild']
        if p == 'lock':
            assert o['exit'] == 0 and o['denied'] and o['stale'] == BUSY
        if p == 'concurrent':
            assert o['race'] == [BUSY,'owns']
        if p == 'replay':
            assert not o['replayed']['owner'] and o['error'] == BUSY
            assert o['replayed']['generation'] == 1
        if p in ('conflict','stale'):
            assert o['error'] == expected
        resumed = o['resumed']
        assert resumed['owner'] and resumed['generation'] == (2 if p in ('lock','replay') else 1)
        assert all(resumed[k] == first[k] for k in ['jobs','next','attempts','cursor','calls','consumed'])
    assert actions == STORY and end['phase'] == 'done'


# The prefix is determined by the named operation, not by the result.
# Each paid action appends reserve, sent, settle. Receipt and author reply
# are separate transactions after report and ask respectively.
CUTS = dict(skill=0,spawn=2,reserve=3,sent=3,childRead=3,report=4,
            inbox=4,consume=5,cancel=3,reply=7,claim=5,draft=7)


def _kill(row, item, actions):
    o, end = row['obs'], row['end']
    p = item['probe']
    n = CUTS[p]
    edge = item['edge'] == 'after'
    prefix, opened = o['prefix'], o['opened']
    k = 1 + n*3 + int(n >= 5) + int(p == 'draft')
    assert prefix['cursor'] == prefix['linked'] == k and prefix['owner']
    assert prefix['attempts'] == prefix['calls'] == n
    assert o['exit'] == -9 and o['cut'] == dict(
        probe=p, hook=item['hook'], automatic=0, calls=opened['calls'])
    assert not opened['owner'] and opened['drafts'] == int(edge and p == 'draft')
    assert opened['generation'] == int(p != 'claim' or edge) == int(o['claimed'])
    assert o.get('sameClaim',False) == o['claimed']
    base = dict(reserve=0,sent=1,inbox=3,cancel=0,reply=0,claim=0,draft=3).get(p,2)
    assert opened['cursor'] == k + base + int(edge and p not in ('claim','draft'))
    assert opened['linked'] == k + base - int(p == 'draft' and not edge)
    assert opened['calls'] == n + int(base>=2)
    assert opened['attempts'] == n + int(base==3 or base==2 and edge)
    if p in ('report','inbox','consume','cancel'):
        if p=='report':
            state = 'reported' if edge else 'ready'
        if p=='inbox':
            state = 'received' if edge else 'reported'
        if p=='consume':
            state = 'consumed' if edge else 'received'
        if p=='cancel':
            state = 'cancelled' if edge else 'ready'
        assert opened['jobs'] == {'r1':state}
    if item['expected'] == 'unknown':
        assert o['blocked'] == o['retry'] == opened['phase'] == end['phase'] == 'unknown'
        assert end['totals']['unknownCost'] == opened['totals']['unknownCost'] > 0
        assert not end['owner'] and end['calls'] == opened['calls']
        assert actions == STORY[:opened['calls']]
        assert 'recovered' not in o
        return
    renewed = o['recovered']
    release = p == 'reserve' and edge or p == 'sent' and not edge
    delivery = p == 'report' or p == 'inbox' and not edge
    assert renewed['cursor'] == renewed['linked'] == opened['cursor'] + int(release or delivery)
    assert renewed['attempts'] == opened['attempts'] and renewed['calls'] == opened['calls']
    assert renewed['totals']['paid'] == opened['totals']['paid']
    assert bool(opened['totals']['reserved']) == release and not renewed['totals']['reserved']
    assert renewed['owner'] == (p != 'draft' or not edge)
    assert renewed['generation'] == opened['generation'] + int(renewed['owner'])
    assert sum(e['kind']=='release' for e in end['events']) == int(release)
    if p == 'cancel':
        assert o['cancel'] == 'cancelChild' and end['jobs'] == {'r1':'cancelled'}
        assert actions == STORY[:3]+['answer'] and end['phase']=='answered'
        assert sum(e['kind']=='cancelChild' for e in end['events']) == 1
    else:
        assert actions == STORY and end['phase'] == 'done'
        assert end['cursor'] == end['linked'] == 27+2*int(release)
        assert end['consumed'] == ['r1'] and end['drafts'] == 1
        if delivery:
            assert renewed['jobs'] == {'r1':'received'}


def verify(rows, before=False):
    assert not before and len(rows) == len(PLAN)*3 == 192
    seen, versions = set(), {}
    for row in rows:
        key, n = row['id'], row['round']
        assert (key,n) not in seen and 1 <= n <= 3
        seen.add((key,n))
        reference = {k:v for k,v in row.items() if k != 'round'}
        assert versions.setdefault(key, reference) == reference, key
        item = PLAN[key]
        probe = item['probe']
        assert row['probe'] == probe and row['revision'] == row['automatic'] == 0
        end, calls = row['end'], row['calls']
        actions = [c['action'] for c in calls]
        prior = charged = 0
        for index,s in enumerate([*row['obs'].get('prior', []),end]):
            current = calls[prior:s['calls']]
            assert all(c['session'] == ('g' if not index else f'version-{index}') for c in current)
            totals = _journal(s, current, probe, prior, charged, missed=key=='D12-08')
            if probe == 'active':
                totals['activeMs'] = item['elapsed']
            if probe == 'life':
                totals['waitMs'] = item['elapsed']
            assert totals == s['totals'], (key,totals,s['totals'])
            charged, prior = totals['paid'], totals['requests']
        assert end['calls'] == len(calls)
        _snapshot_totals(row)
        if key.startswith('D10'):
            _budget(row,item,actions)
        elif key.startswith('D11'):
            _clocks(row,item,actions)
        else:
            _kill(row,item,actions)
    assert versions.keys() == PLAN.keys()
    return dict(records=len(rows),kills=sum(r['obs'].get('exit')==-9 for r in rows))
