"""Verify sibling isolation and request finality from the two durable frontiers."""
import json
from pathlib import Path

PLAN = json.loads(Path(__file__).with_name('history.json').read_text(encoding='utf-8'))
ANSWER = '别写成亲见，明确说是听说。'
BUSY = {'error': 'checkpoint_busy'}
CONFLICT = {'error': 'request_conflict'}
BAD = {'error': 'checkpoint_conflict'}
CANCEL = dict(op='cancelChild', request='cancel', run='r2', token=False)
STEP = ['reserve', 'sent', 'settle']


def kinds(state):
    return [e[0] for e in state['events']]


def balance(state, *others):
    """Reconstruct each held request; zero inner units mean fixed scheduling."""
    paid = held = unknown = requests = 0
    for line in (state, *others):
        request, sent = None, False
        for kind, run, *data in line['events']:
            if kind == 'reserve':
                assert request is None
                inner, outer, units = data
                assert 0 <= inner <= 16384 and 0 < outer <= 16384
                assert units == (inner or outer) + 4 * 2048
                request, sent = (run, units), False
            elif kind == 'sent':
                assert not sent and request[0] == run
                sent = True
            elif kind == 'release':
                assert not sent and request[0] == run
                request = None
            elif kind == 'settle':
                assert sent and request[0] == run
                assert 0 <= data[0] <= 2048
                paid += request[1] - 4 * (2048 - data[0])
                requests += 1
                request = None
            elif kind == 'late':
                assert sent and request[0] == run
            else:
                assert kind in ('start', 'reply', 'received', 'cancelChild')
        if request:
            requests += 1
            if sent:
                unknown += request[1]
            else:
                held += request[1]
    return paid, held, unknown, requests


def accounting(state, *others):
    t = state['totals']
    paid, reserved, unknown, count = balance(state, *others)
    assert t['reserved'] == reserved and t['unknownCost'] == unknown
    assert t['requests'] == count <= 32
    assert t['feeLeft'] == 245760 - t['paid'] - reserved - unknown >= 0
    assert t['paid'] == paid


def cuts(row, *names):
    assert row['cuts'] == [dict(hook=name, exit=-9) for name in names]


def branch(r, p, fixed):
    n = int(r['id'][1:])
    a = r['prior']
    hook = p.get('hook', 'sent' if n in (29, 31) else 'reserve')
    child = p.get('run') == 'r1'
    first = p.get('first') == 'recover'
    assert r['revision'] == 0 and r['simulator'] == int(hook == 'journal/settle')
    if n == 29:
        cuts(r)
    elif hook == 'journal/release':
        cuts(r, 'reserve', hook)
    else:
        cuts(r, hook)
    if n == 32:
        prefix = ['start'] + (STEP + ['reply']) * 9
    else:
        prefix = ['start'] + STEP * int(child)
    tail = {'event/reserve': [], 'journal/reserve': ['reserve'], 'reserve': ['reserve'],
            'journal/release': ['reserve', 'release'], 'sent': STEP[:2], 'journal/settle': STEP}[hook]
    assert kinds(a) == prefix + tail
    assert all(e[1] == p.get('run', 'lead') for e in a['events'][len(prefix):])
    assert a['linked'] == len(prefix + tail) - int(hook.startswith('journal/'))
    assert a['state'] == 'running'
    previous = r['previous'] if n == 32 else []
    accounting(a, *previous)
    assert r['cancelReplay'] == r['cancel'] == dict(op='cancel', request='stop-a', token=False)
    if first:
        if hook == 'sent':
            assert r['early'] == {'error': 'unknown'}
        else:
            assert r['early']['op'] == 'recover' and r['early']['token']
    if n in (25, 28):
        assert r['raw'] == (['start'] if n == 25 else ['start', 'reserve'])
        assert r['status'] == BAD and r['step'] == 'open'
        assert r['stop']['op'] == 'stop' and not r['calls']
        return

    c, b, f = r['closed'], r['sibling'], r['final']
    assert c['state'] == f['state'] == 'cancelled' and not f['owner']
    if fixed:
        assert not c['owner']
    assert r['oldRestore'].get('error') in ('checkpoint_busy', 'unknown', 'draft_conflict', 'checkpoint_conflict')
    assert f['events'] == c['events'] and f['totals'] == b['totals']
    assert c['events'][:len(a['events'])] == a['events']
    assert r['claim']['token'] and r['second']['token']
    assert b['generation'] == 2 and b['linked'] == len(b['events'])
    assert c['totals']['paid'] == a['totals']['paid']
    assert c['totals']['activeMs'] == f['totals']['activeMs'] == 0
    accounting(c, *previous)
    last = [{"events": r['lastEvents']}] if n == 32 else []
    accounting(f, b, *previous, *last)
    if n == 30:
        assert r['rival'] == BUSY
    if n == 31:
        assert r['foreign']['phase'] == 'waiting' and r['other']['token']
        assert r['foreignTotals']['requests'] == 1 and not r['foreignTotals']['unknownCost']
    if n == 29:
        assert r['late'] == {'error': 'draft_conflict'}
        assert kinds(c) == kinds(a) + ['late']
    if n == 32:
        assert a['totals']['requests'] == 31
        if fixed:
            assert c['totals']['requests'] == 30 and f['totals']['requests'] == 32
            assert r['lastAsk']['phase'] == 'waiting' and r['limit'] == {'error': 'request_limit'}
        else:
            assert r['lastAsk'] == BUSY and f['totals']['requests'] == 31

    stuck = not fixed and n in (5, 6, 9, 10, 30, 32)
    blocked = stuck or n in (26, 27) or hook == 'sent'
    if blocked:
        assert r['ask'] == r['again'] == BUSY and kinds(b) == ['start']
        assert f['totals'] == a['totals']
        assert not any(x['session'] == 'b' for x in r['calls'])
        if n != 29:
            assert r['replay'] == (CONFLICT if n == 26 else BUSY)
        return
    assert r['ask']['phase'] == 'waiting' and r['reply']['phase'] == 'ready'
    assert r['second']['phase'] == 'waiting'
    assert kinds(b) == ['start'] + STEP + ['reply'] + STEP * int(n != 32)
    if n != 32:
        assert r['advance']['phase'] == 'ready'
        assert r['calls'] == [dict(session='b', run='lead')] * 2
    assert c['linked'] == f['linked'] == len(c['events'])
    receipt = r['replay']
    assert receipt['request'] == 'step'
    if hook == 'event/reserve':
        assert c['step'] == 'notExecuted' and receipt['notExecuted'] and not receipt['token']
        assert not receipt['released'] and kinds(c) == prefix
    else:
        release = hook != 'journal/settle'
        expected = ['reserve', 'release'] if release else STEP + ['received'] * int(child and first)
        assert kinds(c) == prefix + expected
        assert receipt['released'] == release
        assert receipt['cursor'] == len(c['events'])
        assert receipt['token'] == first
        assert c['step'] == ('published' if first else 'historical')
        if not first:
            assert receipt['historical'] and receipt['kind'] == ('release' if release else 'settle')
    assert not f['totals']['reserved'] and not f['totals']['unknownCost']


def history(r, p, fixed):
    n = int(r['id'][1:])
    a, b, c, f = (r[k] for k in ('prior', 'before', 'after', 'final'))
    reply = n <= 12 or n in (25, 26, 33, 34, 35, 36)
    sent = n in (31, 32)
    lifetime = p.get('validity') == 'lifetime'
    absent = n in (1, 2, 3, 4, 25, 13, 14, 15, 16, 27, 28, 29, 30, 32)
    linked = p.get('stage') == 'linked'
    op = 'reply' if reply else 'cancelChild'
    hook = (('event/reply' if reply else 'intent/after') if absent else
            ('reply' if reply else 'committed') if linked else 'journal/' + op)
    cuts(r, hook, *(['journal/cancelChild'] if n == 28 else []))
    assert r['simulator'] == int(sent)
    assert r['revision'] == int(p.get('validity') == 'edited')
    prelude = STEP + ['reply'] if lifetime and not reply else []
    prefix = ['start'] + prelude + STEP * 2 + STEP[:2] * int(sent)
    assert kinds(a) == prefix + [op] * int(not absent)
    assert a['linked'] == len(prefix) + int(linked)
    assert a['generation'] == int(reply or sent) and not a['owner']
    assert a['totals']['activeMs'] == 0
    assert a['totals']['waitMs'] == 86399999 * int(lifetime)
    assert not b['owner'] and b['events'] == c['events']
    for state in (a, b, c, f):
        accounting(state)
        assert state['totals']['paid'] == a['totals']['paid']
        assert state['totals']['unknownCost'] == (10680 if sent else 0)
    assert b['totals'] == c['totals'] == f['totals']
    if lifetime:
        assert b['totals']['activeMs'] == int(n != 3)
        assert b['totals']['waitMs'] == 86399999 + int(n == 3)
    elif n in (25, 26):
        assert b['totals']['waitMs'] == 7200000 * int(n == 25)
        assert b['totals']['activeMs'] == 7200000 * int(n == 26)
    elif p.get('validity') == 'active' or n in (27, 28, 31, 32, 33, 34):
        assert b['totals']['activeMs'] == 180000
    if n == 35:
        assert r['conflict'] == CONFLICT

    # A valid retry may carry the original token. It cannot create a fresh
    # owner when replayed after an edit or clock deadline.
    valid = p.get('validity') == 'valid' or n in (25, 29, 30, 35)
    reason = ('unknown' if sent else 'draft_conflict' if r['revision'] else 'expired')
    for action, state in [('restore', c), ('recoverAgain', f)]:
        ok = valid or action == 'recoverAgain' and n == 36
        assert state['owner'] == ok
        assert state['generation'] == a['generation'] + (int(valid) + int(action == 'recoverAgain' and ok))
        if ok:
            assert r[action]['op'] == 'recover' and r[action]['token']
        else:
            assert r[action] == {'error': reason}
    if n != 36:
        assert r['second'] == r['replay']
    if reply:
        assert not r['calls'][2:] and len(r['calls']) == 2
        assert b['dialog'] == (['非原对话'] if n == 33 else [ANSWER] if linked else [])
        assert b['step'] == ('published' if linked else 'intent')
        assert a['events'] == f['events']
        assert [v[2] for v in f['events'] if v[0] == 'reply'] == ([] if absent else [ANSWER])
        if absent:
            assert c['dialog'] == f['dialog'] == []
            assert c['step'] == f['step'] == 'notExecuted'
            assert r['replay'] == dict(request='step', phase='waiting', released=False,
                                       notExecuted=True, token=False)
            assert c['linked'] == f['linked'] == 7
            return
        if n in (33, 34, 36) or not fixed and p['expect'] == 'historical':
            assert r['replay'] == (CONFLICT if n == 34 else BUSY)
            assert c['dialog'] == b['dialog'] and c['linked'] == 7 and c['step'] == 'intent'
            if n != 36:
                assert c == f
                return
        else:
            assert c['linked'] == 8 and c['dialog'] == [ANSWER]
        assert f['linked'] == 8 and f['dialog'] == [ANSWER]
        archived = p['expect'] == 'historical'
        assert f['step'] == ('historical' if archived else 'published')
        if archived:
            assert f['state'] == 'waiting'
        expected = dict(request='step', phase='ready', cursor=8, released=False, token=not archived)
        if archived:
            expected['historical'] = True
        assert r['second'] == expected
        return

    assert len(r['calls']) == int(lifetime)
    assert a['pending'] == ([] if linked else ['cancel'])
    assert (a['cancel'] is not None) == linked
    assert f['step'] == ('open' if sent else 'none')
    held = not fixed and n in (14, 15, 16, 28, 32)
    if held:
        assert r['replay'] == {'error': 'draft_conflict' if n == 16 else 'expired'}
        assert f['pending'] == ['cancel'] and f['cancel'] is None
    else:
        unused = p['expect'] == 'notExecuted'
        expected = dict(CANCEL)
        if unused:
            expected['notExecuted'] = True
        assert r['replay'] == expected
        assert f['cancel'] == dict(work='ferry', root='g', session='g',
                                   **{k: x for k, x in expected.items() if k != 'token'})
        assert not f['pending']
        if n in (13, 29):
            assert c['pending'] == ['cancel'] and c['cancel'] is None
        elif fixed or n != 31:
            assert c['cancel'] == f['cancel'] and not c['pending']
    if n == 30:
        assert r['early'] == CANCEL and b['cancel'] == f['cancel']
    if n == 31:
        assert c['linked'] == (10 if fixed else 9)
    if n in (27, 28, 29):
        assert f['alternate'] == dict(work='ferry', root='g', session='g', request='alternate',
                                     op='cancelChild', run='r1' if n == 29 else 'r2')
    else:
        assert f['alternate'] is None
    expected_events = []
    if n in (27, 28, 29):
        expected_events.append(['cancelChild', 'r1' if n == 29 else 'r2', 'alternate'])
    if not absent or n in (13, 29, 30):
        expected_events.append(['cancelChild', 'r2', 'cancel'])
    assert f['events'] == a['events'][:len(prefix)] + expected_events
    assert f['linked'] == len(f['events'])
    assert f['jobs'] == {key: 'cancelled' if any(e[1] == key for e in expected_events)
                         else 'ready' for key in ('r1', 'r2')}


def verify(rows, fixed):
    assert __debug__ and len(rows) == 3 * len(PLAN) == 204
    assert {(r['id'], r['sample']) for r in rows} == {(i, j) for i in PLAN for j in range(1, 4)}
    first = {}
    for r in rows:
        key = r['id']
        assert r['automatic'] == r['drafts'] == 0
        item = {k: x for k, x in r.items() if k != 'sample'}
        assert first.setdefault(key, item) == item, key
        try:
            (branch if key[0] == 'B' else history)(r, PLAN[key], fixed)
        except AssertionError as err:
            raise AssertionError((key, r['sample'], fixed)) from err
