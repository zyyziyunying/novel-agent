"""R3 round controls. Recompute all goal durations and charges from compact event rows."""
from collections import Counter
from copy import deepcopy
import json

GOAL = '核实姓名，只据授权材料拟稿。'
APPEND = '\n补充：补充说明。'
CLOSED, BUSY = 'draft_conflict', 'checkpoint_busy'
CUTS = {17: 'journal/reply', 18: 'reserve', 21: 'sent', 25: 'round/first', 26: 'round/published'}


def same(observed, expected):
    def encode(r):
        return json.dumps(r, ensure_ascii=False, allow_nan=False, sort_keys=True)
    assert encode(observed) == encode(expected), (observed, expected)


def ledger(sessions, stops, now):
    active = wait = paid = reserved = unknown = count = 0
    for s in sessions:
        t = s['events'][0][1]
        waiting = False
        held = sent = 0
        for key, at, *data in s['events'][1:]:
            assert t <= at <= now
            if waiting:
                wait += at - t
            else:
                active += at - t
            t = at
            if key == 'reserve':
                assert not (held or sent or waiting)
                held = data[1]
                count += 1
            elif key == 'sent':
                assert held and not sent
                sent, held = held, 0
            elif key == 'release':
                assert held and not sent
                held = 0
                count -= 1
            elif key == 'settle':
                assert sent and not held
                paid += sent - 4 * (2048 - data[1])
                sent = 0
                waiting = data[0] == 'ask'
            else:
                assert key == 'reply' and waiting
                waiting = False
        reserved += held
        unknown += sent
        end = stops.get(s['id'], now)
        assert end == -1 or t <= end <= now
        if waiting:
            wait += end - t
        elif s['phase'] != 'done':
            active += 180000 if end == -1 else end - t
    left = 245760 - paid - reserved - unknown
    assert left >= 0 and count <= 32
    return dict(activeMs=active, waitMs=wait, paid=paid, reserved=reserved, unknownCost=unknown,
                requests=count, feeLeft=left)


def session(row, name, operations='', *, at=1000, start=None, ctl=1, generation=0, parent=None,
            owner=True, blocked=None, limit=10, ahead=0):
    # The observed inner input length is the billable measurement. All charges,
    # sequence positions, action kinds, timestamps and output lengths are checked.
    # a/r = ask/reply, t/d = tool/draft, p/l/u = pending/released/unknown
    events = [['start', at if start is None else start]]
    phase = 'ready'
    for item in operations:
        op, tick = item if isinstance(item, tuple) else (item, at)
        if op == 'r':
            events.append(['reply', tick])
            phase = 'ready'
            continue
        units = row['events'][len(events)][2]
        assert type(units) is int and 0 < units <= 16384
        events.append(['reserve', tick, units, units + 8192])
        if op == 'p':
            continue
        if op == 'l':
            events.append(['release', tick])
            continue
        events.append(['sent', tick])
        if op == 'u':
            phase = 'unknown'
            continue
        kind, size, phase = {
            'a': ('ask', 30 if name == 'g' else 32, 'waiting'),
            't': ('tool', 53, 'ready'),
            'd': ('replace', 55 if name == 'g' else 65, 'done'),
        }[op]
        events.append(['settle', tick, kind, size])
    same(row, dict(id=name, limit=limit, parent=parent, control=ctl, owner=owner, blocked=blocked,
                   phase=phase, cursor=len(events), linked=len(events) - ahead,
                   generation=generation, events=events))


def control(round_no=1, stops=None, recorded=False, *, retired=False):
    return dict(round=round_no, control=round_no + int(retired), stops=stops or {}, recorded=recorded)


def check(row, fixed):
    key = row['id']
    n = int(key[1:]) + (24 if key.startswith('X') else 0)
    ss = row.get('sessions', [])
    g = ss[0] if ss else None
    b = ss[1] if len(ss) > 1 else None
    obs = row['observed']
    now = 1000
    cuts = [dict(hook=CUTS[n], exit=-9)] if n in CUTS else []
    group = ss
    length = 2
    if n <= 9:
        now += 7200000
        ready, retry = n <= 4 or n == 9, n in (3, 4, 7, 8)
        closed = fixed or retry or n == 9
        failed = not closed and ready
        final = control(2, {'g': 1000} if closed else {}, True)
        session(g, 'g', 'ar' if ready else 'a', owner=False, blocked='expired' if failed else CLOSED)
        seq = ['a'] if failed else ['a', ('r', now), ('t', now)]
        session(b, 'b', seq, ctl=2, generation=int(not failed), parent='g',
                owner=not failed, blocked='expired' if failed else None)
        instruction = GOAL + ('\n回答：别写成亲见，明确说是听说。' if ready else '') + ('' if retry else APPEND)
        initial = [g, dict(b, events=b['events'][:4])]
        same(obs, dict(ready=ready, retry=retry, reopen=n % 2 == 0, oldOwner=not fixed,
                       input=instruction, instruction=instruction, grants=['edit', 'read'], oldStep=CLOSED,
                       before=ledger(initial, final['stops'], 1000), waited=ledger(initial, final['stops'], now),
                       restore='expired' if failed else 'waiting', reply='expired' if failed else 'ready',
                       step='expired' if failed else 'ready', oldRestore='expired' if failed else CLOSED,
                       replayed='reselect', newOwner=not failed))
    elif n <= 12:
        names = ['g', 'b1', 'b2', 'b3', 'b4']
        sealed = fixed and n != 12
        length = 5 if sealed else 4
        completed = {10: [1, 2, 3, 4], 11: [10, 20, 30, 31], 12: [0] * 4}[n]
        same(obs, dict(allocations=[dict(parent=names[i], requests=count,
                       result='request_limit' if i == 3 and not sealed else 'add')
                       for i, count in enumerate(completed)],
                       last=['waiting', 'request_limit'] if n == 11 and fixed else []))
        switches = 0 if n == 12 else 5 if n == 11 and fixed else 4
        final = control(switches + 1, {k: 1000 for k in names[:switches]} if sealed else {})
        for i, s in enumerate(ss):
            seq = 'ar' * (completed[i] - (completed[i - 1] if i else 0)) if i < 4 else ('a' if n == 11 else '')
            # Current branches keep all ten slots. Sealed versions contribute
            # their exact attempts, so the 32nd available action has limit 1.
            left = 32 - (completed[i - 1] if sealed and i else i * 10)
            limit = min(left, 10)
            session(s, names[i], seq, ctl=1 if n == 12 else i + 1, owner=not (sealed and i < switches),
                    parent=names[i - 1] if i else None, limit=limit, blocked=CLOSED if i < switches else None)
    elif n == 13:
        now, length = 1034, 4
        final = control(2, {'g': 1011, 'b': 1011} if fixed else {})
        session(g, 'g', owner=False, blocked=CLOSED)
        session(b, 'b', 'a', start=1003, at=1007, parent='g', owner=False, blocked=CLOSED)
        session(ss[2], 'h', 'a', start=1009, at=now, generation=1)
        session(ss[3], 'c', 'a', at=1011, ctl=2, parent='g', owner=False)
        group = [g, b, ss[3]]
        same(obs, dict(switch=final, restore='ready', step='waiting', other=ledger([ss[2]], {}, now)))
    elif n == 14:
        final = control(2)
        session(g, 'g', 'td', owner=False, blocked=CLOSED)
        session(b, 'b', 'td', parent='g', owner=False, blocked=CLOSED)
        same(obs, dict(old=CLOSED, selected='ok', replay='ok',
                       drafts=[['g', 2, True, 'pending'], ['b', 1, False, 'pending']]))
    elif n == 15:
        now = 1015
        final = control(3, {'g': 1003, 'b': 1015} if fixed else {}, True)
        session(g, 'g', owner=False, blocked=CLOSED)
        session(b, 'b', 'a', at=1008, parent='g', ctl=2, owner=False, blocked=CLOSED)
        same(obs, dict(changed='request_conflict', replay='reselect', step='waiting',
                       choose='reselect', again='reselect'))
    elif n == 16:
        now = 181000
        final = control(2, {'g': 180999} if fixed else {})
        session(g, 'g', owner=not fixed, blocked='expired')
        session(b, 'b', at=180999, parent='g', ctl=2, blocked='expired')
        same(obs, dict(prior=ledger(group, final['stops'], 180999), step='expired'))

    elif n <= 21:
        now = 1011 if n in CUTS else 1000
        final = control(2, {'g': now} if fixed else {}, True)
        pre = obs['preEvents']
        seq = {17: ['a', ('r', 1011)], 18: [('p', 1011)], 19: 't', 20: 'a', 21: [('u', 1011)]}[n]
        session(pre, 'g', seq, generation=int(n != 20), owner=n not in CUTS,
                ahead=int(n == 17), blocked='unknown' if n == 21 else None)
        session(g, 'g', [('l', 1011)] if n == 18 else seq,
                generation={17: 2, 18: 2, 19: 1, 20: 0, 21: 1}[n],
                owner=not fixed and n != 21, blocked='unknown' if n == 21 else CLOSED)
        session(b, 'b', 'a' if n != 21 else '', at=now, ctl=2, parent='g')
        assert pre['events'] == g['events'][:pre['cursor']]
        prior = final if n == 21 else control()
        expected = dict(first='reselect' if n == 21 else BUSY, prior=prior, preEvents=pre,
                        preTotals=ledger([pre], prior['stops'], now),
                        choose='reselect', add='add', step='waiting' if n != 21 else BUSY,
                        instruction=GOAL + ('\n回答：只写听说。' if n == 17 else '') + APPEND)
        if n != 21:
            expected.update(finish='waiting' if n == 20 else 'ready')
        if n in CUTS:
            expected.update(replay=BUSY if n == 21 else 'ready')
        if n in (17, 18):
            expected.update(released=n == 18)
        same(obs, expected)
    elif n <= 24:
        length = 0 if n == 24 else 1
        damaged = n == 24
        accepted = not fixed and not damaged
        prior = control(2, recorded=True) if accepted else control()
        final = control(prior['round'], {'g': -1, 'b': -1} if damaged else {'g': -1}, accepted, retired=True)
        if not damaged:
            session(g, 'g', blocked='expired')
        reason = 'checkpoint_conflict' if damaged else 'expired'
        same(obs, dict(first='reselect' if accepted else reason, prior=prior,
                      seal='revoke' if n == 23 else 'stop', sealed=final))
    else:
        now, length = 1017, 3
        end = 1014 if n == 25 else 1011
        final = control(2, {'g': end, 'b': end}, True)
        same(obs, dict(cut=control() if n == 25 else final, replay='reselect', observed=final,
                      again='reselect', step='waiting'))
        session(g, 'g', owner=False, blocked=CLOSED)
        session(b, 'b', 'a', owner=False, parent='g', blocked=CLOSED)
        session(ss[2], 'c', 'a', at=now, ctl=2, parent='g')

    assert len(ss) == length
    calls = sum(e[0] == 'settle' for s in ss for e in s['events']) if n != 24 else 1
    expected = dict(id=key, sample=row['sample'], cuts=cuts, observed=obs, final=final,
                    now=now, automatic=0, calls=calls, headsPreserved=True,
                    revision=2 if n == 14 else 0, covered=0)
    if n == 24:
        expected.update(damaged='checkpoint_conflict')
    else:
        expected.update(sessions=ss, totals=ledger(group, final['stops'], now))
    same(row, expected)


def verify(rows, fixed):
    keys = [f'A{i:02}' for i in range(1, 25)] + (['X01', 'X02'] if fixed else [])
    assert all(type(row['sample']) is int for row in rows)
    assert Counter((row['id'], row['sample']) for row in rows) == Counter((k, s) for k in keys for s in range(3))
    seen = {}
    for r in rows:
        check(r, fixed)
        content = {key: value for key, value in r.items() if key != 'sample'}
        same(content, seen.setdefault(r['id'], content))
    return dict(rows=len(rows), kills=sum(len(r['cuts']) for r in rows),
                expiredWaits=sum(r['observed'].get('restore') == 'expired' for r in rows),
                fourthDenied=sum(r['id'] == 'A10' and r['observed']['allocations'][3]['result'] == 'request_limit'
                                 for r in rows),
                badClockSwitches=sum(r['id'] in ('A22', 'A23') and r['observed']['first'] == 'reselect'
                                     for r in rows))


def negative(rows):
    # Check individual rows to avoid rejecting solely due to sample mismatches.
    changes = [
        ('A01', 'totals.activeMs', 7200000), ('A02', 'observed.restore', 'expired'),
        ('A03', 'observed.input', ''), ('A04', 'observed.newOwner', False),
        ('A05', 'totals.waitMs', 14400000), ('A06', 'observed.reply', 'expired'),
        ('A07', 'observed.oldStep', 'ready'), ('A08', 'observed.oldOwner', True),
        ('A09', 'totals.requests', 0), ('A10', 'sessions.3.limit', 2),
        ('A11', 'observed.last.1', 'add'), ('A12', 'sessions.3.limit', 10),
        ('A13', 'final.stops.b', 1000), ('A13', 'observed.other.activeMs', 0),
        ('A14', 'observed.drafts.1.2', True), ('A15', 'observed.changed', 'reselect'),
        ('A16', 'totals.activeMs', 179999), ('A17', 'observed.preEvents.linked', 5),
        ('A18', 'observed.released', False), ('A19', 'observed.first', 'reselect'),
        ('A20', 'observed.first', 'reselect'), ('A21', 'totals.unknownCost', 0),
        ('A21', 'observed.step', 'waiting'), ('A22', 'observed.prior.round', 2),
        ('A23', 'observed.seal', 'expired'), ('A24', 'observed.first', 'reselect'),
        ('X01', 'observed.cut.control', 2), ('X02', 'observed.observed.stops.g', 1014),
        ('X01', 'cuts.0.exit', 0), ('X02', 'cuts.0.hook', 'round/first'),
    ]
    for ident, path, value in changes:
        row = deepcopy(next(r for r in rows if r['id'] == ident))
        parts = [int(p) if p.isdigit() else p for p in path.split('.')]
        parent = row
        for p in parts[:-1]:
            parent = parent[p]
        assert parent[parts[-1]] != value
        parent[parts[-1]] = value
        try:
            check(row, True)
        except AssertionError:
            continue
        raise AssertionError((ident, path))
    return len(changes)
