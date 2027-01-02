"""Check order-sensitive outcomes, not the candidate's status descriptions."""
import json
from pathlib import Path

PLAN = json.loads(Path(__file__).with_name('cross.json').read_bytes())
BUSY = {'error': 'checkpoint_busy'}
EXPIRED = {'error': 'expired'}
NEGATIVE = dict(request='one', op='cancelChild', token=False, notExecuted=True)
CANCELLED = dict(request='two', op='cancelChild', token=False)
ANSWER = '只写听说。'


def check_snapshot(s):
    t = s['totals']
    assert all(type(n) is int and n >= 0 for n in t.values())
    assert t['requests'] <= 32 and t['reserved'] * t['unknownCost'] == 0
    assert t['feeLeft'] + t['paid'] + t['reserved'] + t['unknownCost'] == 245760
    assert 1 <= s['linked'] <= s['cursor'] == len(s['events'])
    assert s['events'][0] == ['start', 1000]
    assert s['attempts'] == sum(kind == 'settle' for kind, tick in s['events'])
    assert [e[1] for e in s['events']] == sorted(e[1] for e in s['events'])


def position(s, linked, cursor):
    assert (s['linked'], s['cursor']) == (linked, cursor)


def reply(o, n, cut):
    if not cut:
        assert o['search']['phase'] == 'ready'
    gap, end = o['gap'], o['end']
    position(gap, 7, 8)
    assert gap['answers'] == [] and gap['state'] == 'waiting'
    if cut:
        position(o['committed'], 7 if n == 5 else 8, 8)
        assert o['committed']['answers'] == ([] if n == 5 else [ANSWER])
    assert o['restore'] == (EXPIRED if cut else {'error': 'draft_conflict'})
    position(end, 8, 8)
    assert end['answers'] == [ANSWER] and not end['owner']
    assert gap['events'] == end['events'] and end['events'][-1] == ['reply', 1000]
    assert end['totals']['requests'] == end['attempts'] == 2
    assert end['totals']['paid'] == gap['totals']['paid'] > 0
    assert end['totals']['activeMs'] == (180000 if cut else 0)
    live = not cut and n >= 3
    assert end['generation'] == 1 + live
    if live:
        assert o['early']['op'] == 'recover' and o['early']['token'] is True
    receipt = dict(request='step', phase='ready', cursor=8, released=False, token=live)
    if not live:
        receipt['historical'] = True
    assert o['original'] == receipt


def siblings(o, n, cut, fixed):
    gap, end, other = o['gap'], o['end'], o['other']
    position(gap, 1, 2)
    assert gap['events'][-1][0] == 'reserve' and gap['totals']['reserved'] == 11380
    assert o['control'] == dict(request='close', op='cancel', token=False)
    assert o['hasCancel'] == cut and o['closed']['state'] == 'cancelled'
    if cut:
        position(o['closed'], 3 if n == 4 else 1, 2 if n == 1 else 3)
    assert o['claim']['phase'] == 'waiting' and o['claim']['token']
    assert o['reply']['phase'] == 'ready'
    assert other['answers'] == ['只写当时的信封。']
    assert end['state'] == 'cancelled' and end['stops'] == [1000]
    assert end['totals'] == other['totals']
    assert end['totals']['activeMs'] == 0 and end['totals']['waitMs'] == 7200000
    assert o['prior']['totals']['paid'] == gap['totals']['paid'] > 0
    live = not cut and n >= 7
    if not fixed and not live:
        assert o['original'] == o['step'] == BUSY
        position(end, 1, 2)
        position(other, 5, 5)
        assert end['totals']['reserved'] == 11380
        return 1
    for s in (o['prior'], end):
        position(s, 3, 3)
        assert s['events'] == gap['events'] + [['release', 1000]]
        assert s['totals']['reserved'] == s['totals']['unknownCost'] == 0
    assert end['generation'] == 1 + live
    assert o['prior']['totals']['requests'] == 1
    assert end['totals']['requests'] == other['attempts'] == 2
    assert end['totals']['paid'] > gap['totals']['paid']
    assert o['step']['phase'] == 'ready'
    position(other, 8, 8)
    receipt = dict(request='step', phase='ready', cursor=3, released=True, token=live)
    if not live:
        receipt.update(historical=True, kind='release')
    assert o['original'] == receipt
    return 2


def controls(o, n, cut, fixed):
    end = o['end']
    position(o['gap'], 4, 4 if cut else 5)
    position(end, 4 if cut else 5, 4 if cut else 5)
    assert o['restore'] == EXPIRED and not end['owner']
    assert end['jobs'] == {'r1': 'ready' if cut else 'cancelled'}
    assert sum(k == 'cancelChild' for k, _ in end['events']) == int(not cut)
    assert end['totals']['requests'] == 1 and end['totals']['activeMs'] == 180000
    if cut:
        assert o['committed'] == (n == 8)
    missed = not fixed and n <= 10
    assert o['pending'] == int(missed)
    assert o['original'] == [EXPIRED if missed else NEGATIVE] + ([] if cut else [CANCELLED])


def flight(o, n, fixed):
    end, sent = o['end'], o['sent']
    late = n <= 14
    assert sent['totals']['unknownCost'] == 11380
    assert end['stops'] == [1017 if late else 56017]
    assert end['totals']['activeMs'] == (17 if late and fixed else 55017)
    assert end['totals']['waitMs'] == 0
    assert end['totals'] == o['closed']['totals']
    position(end, 3 if late else 4, 4)
    assert end['events'] == sent['events'] + [['late' if late else 'settle', 56017]]
    assert end['totals']['requests'] == 1 and end['state'] == 'cancelled'
    if late:
        assert o['returned'] == {'error': 'draft_conflict'} and o['original'] == BUSY
        assert end['totals']['unknownCost'] == 11380 and end['totals']['paid'] == 0
    else:
        assert o['returned']['phase'] == 'waiting' and o['original'] == o['returned']
        assert end['totals']['unknownCost'] == 0 < end['totals']['paid']


def grants(o, n):
    committed = n % 2 == 0
    assert o['committed'] == committed
    if n < 11:
        assert o['rows'] == int(committed)
        assert o['retry'] == dict(request='g', op='start', token=False)
        assert o['initial']['owner'] == (not committed)
        position(o['initial'], 1, 1)
        assert o['initial']['generation'] == 0
    else:
        assert not o['gap']['owner'] and o['gap']['generation'] == int(committed)
        assert o['retry']['token'] and o['retried']['generation'] == 1
        assert o['retried']['owner'] == (not committed)
        if committed:
            assert o['attempt'] == BUSY
    if n != 11:
        assert o['claim']['op'] == 'recover' and o['claim']['token']
    assert o['attempt' if n == 11 else 'ask']['phase'] == 'waiting'
    position(o['end'], 4, 4)
    assert o['end']['generation'] == 1 + (n == 12)
    assert o['end']['totals']['requests'] == 1 and o['end']['owner']


def verify(rows, fixed):
    for r in rows:
        key, o = r['id'], r['obs']
        n, cut = int(key[1:]), key.startswith('X')
        assert not cut or fixed
        hooks = [PLAN[key]['hook']] if cut else []
        for state in o.values():
            if isinstance(state, dict) and 'events' in state:
                check_snapshot(state)
        if 'original' in o:
            assert o['original'] == o['again']
        session = 'g'
        if (cut and n in (5, 6)) or (not cut and n <= 4):
            session = 'g' if cut else 'fix'
            if fixed:
                hooks.insert(0, 'journal/reply')
                reply(o, n, cut)
                calls = 2
            else:
                assert o['search'] == {'error': 'visibility'}
                position(o['firstFailure'], 1, 1)
                assert o['firstFailure']['attempts'] == 0
                calls = 0
        elif n <= (4 if cut else 8):
            hooks.insert(0, 'journal/reserve')
            session = 'b'
            calls = siblings(o, n, cut, fixed)
        elif n <= (8 if cut else 12):
            hooks = ['intent/after'] + (hooks if cut else ['journal/cancelChild'])
            controls(o, n, cut, fixed)
            calls = 0
        elif not cut:
            flight(o, n, fixed)
            calls = 1
        else:
            grants(o, n)
            calls = 1
        assert r['cuts'] == [dict(hook=h, exit=-9) for h in hooks]
        assert r['calls'] == [dict(session=session, run='lead')] * calls
        assert r['revision'] == int(fixed and not cut and n <= 4)
    return dict(records=len(rows), kills=sum(len(r['cuts']) for r in rows))
