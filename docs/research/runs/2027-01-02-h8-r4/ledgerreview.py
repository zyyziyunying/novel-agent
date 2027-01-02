"""Reconstruct the 30 additional R4 probes on the first and final candidates."""
from functools import lru_cache
from pathlib import Path
import runpy
from types import SimpleNamespace

if not __debug__:
    raise RuntimeError('Enable assertions when checking the review records')

R3 = Path(__file__).resolve().parent.parent / '2027-01-01-h8-r3'
H = SimpleNamespace(**runpy.run_path(str(R3 / 'historycheck.py')))
WIRE = runpy.run_path(str(R3 / 'timecheck.py'))['wire']()
START, CALL, ACTIVE, LIFE = 1000, 60000, 180000, 86400000
BUSY, CLOSED, UNKNOWN = dict(error=H.BUSY), dict(error=H.CLOSED), dict(error='unknown')
EXPIRED = dict(error='expired')
RELEASED = dict(request='step', phase='ready', historical=True, released=True,
                kind='release', cursor=3, token=False)
CLOSE = dict(op='cancel', request='close', token=False)
CHILD = dict(op='cancelChild', request='two', token=False)
LEAD, SIBLING = dict(session='g', run='lead'), dict(session='b', run='lead')
ANSWER = WIRE.PLAN['correction']
READER = dict(H.DECISIONS['first'], args=dict(H.DECISIONS['first']['args'], key='reader'))
QUESTION = dict(kind='ask', text='保留信封状态吗？')


@lru_cache(maxsize=None)
def widths(scene):
    """Rebuild both UTF-16 envelopes from the fixture, including inherited answers."""
    scheduled = scene in ('first', 'second')
    child = scene == 'reader'
    instruction = '核实姓名，只据授权材料拟稿。'
    if scene == 'sibling':
        instruction += '\n补充：先问作者。'
    if scene == 'inherited':
        instruction += f'\n回答：{ANSWER}\n补充：只写听说。'
    session = dict(target=1, permission=1, observer=None, instruction=instruction,
                   grants=['read', 'edit'] + ['delegate'] * scheduled)
    text = WIRE.PLAN['first']
    pin = WIRE.prose(2, 'v2', text)
    task = WIRE.make_task(session, [WIRE.location(pin)], child)
    history = []
    if scene == 'searched':
        tool = H.DECISIONS['tool']
        history = [dict(decision=tool, observation=WIRE.observation(tool, [(pin, text)], 1))]
    elif scene == 'answered':
        history = [dict(decision=H.DECISIONS['ask']), dict(author=ANSWER)]
    elif scene == 'second':
        history = [dict(decision=H.DECISIONS['first'], observation=dict(run='r1'))]
    tail = dict(tools=12 - int(scene in ('searched', 'second', 'reader')),
                decisions=10 - int(child or bool(history)), readUnitsPerQuery=4096, time=CALL)
    outer = WIRE.wire_units(task, history, tail, child)
    scope = WIRE.EMPTY_SCOPE if child else dict(kind='prose', first=2, last=2, until=100)
    inner = 0 if scheduled else WIRE.wire_units(dict(task, scope=scope), history, tail, child)
    return inner, outer


def units(action):
    return WIRE.units(WIRE.encode(action))


def cost(scene, action=None):
    inner, outer = widths(scene)
    return (inner or outer) + 4 * (2048 if action is None else units(action))


def totals(*settled, reserve=None, unknown=None, active=0, wait=0):
    paid = sum(cost(scene, action) for scene, action in settled)
    held = cost(reserve) if reserve else 0
    sent = cost(unknown) if unknown else 0
    return dict(activeMs=active, waitMs=wait, paid=paid, reserved=held, unknownCost=sent,
                requests=len(settled) + int(bool(reserve or unknown)),
                feeLeft=245760 - paid - held - sent)


def cuts(*hooks):
    return [dict(hook=hook, exit=-9) for hook in hooks]


def recover(request, cursor, phase='ready'):
    return dict(op='recover', request=request, cursor=cursor, phase=phase, token=True)


def step(request, cursor, phase='ready'):
    return dict(request=request, cursor=cursor, phase=phase, released=False, token=True)


def reserve(scene, run='lead'):
    return ['reserve', run, *widths(scene), cost(scene)]


def prefix(*settled):
    events = [['start', 'lead']]
    for scene, action in settled:
        events.extend([reserve(scene), ['sent', 'lead'], ['settle', 'lead', units(action)]])
    return events


def proof(events, linked, balance, **changes):
    row = dict(events=events, linked=linked, generation=1, owner=False, blocked=None,
               state='running', dialog=[], jobs={}, totals=balance, step='open',
               pending=[], cancel=None, alternate=None)
    return dict(row, **changes)


def reply_case(name, fixed):
    missing = name == 'introFp'
    conflict = name == 'validDialog'
    denied = conflict and fixed
    settled = [('lead', H.DECISIONS['tool']), ('searched', H.DECISIONS['ask'])]
    events = prefix(*settled) + [['reply', 'lead', ANSWER]] * (not missing)
    prior = proof(events, 7, totals(*settled), state='waiting', step='intent',
                  dialog=['非原对话'] if conflict else [])
    after = dict(prior, owner=True, generation=2)
    if missing:
        after.update(step='notExecuted')
        restore, replay = recover('first', 7, 'waiting'), dict(error=H.DENIED)
    elif denied:
        after, restore, replay = prior, dict(error=H.BAD), BUSY
    else:
        after.update(linked=8, state='running', dialog=[ANSWER], step='published')
        restore, replay = recover('first', 8), step('step', 8)
    advance = not (missing or denied)
    return dict(case=name, cuts=cuts('event/reply' if missing else 'journal/reply'),
                prior=prior, restore=restore, after=after, replay=replay,
                dispatch=step('req-3', 11, 'waiting') if advance else BUSY,
                calls=[LEAD] * (2 + advance), auto=0)


def cancellation_case(name, fixed):
    committed = name == 'singleEvent'
    expired = name.startswith('single')
    # The child process is killed inside its fixture. The parent's call log
    # excludes that dispatch. Its sent event and full charge must survive.
    settled = [(key, H.DECISIONS[key]) for key in ('first', 'second')]
    sent = prefix(*settled) + [reserve('reader', 'r2'), ['sent', 'r2']]
    balance = totals(*settled, unknown='reader', active=CALL * expired)
    cancel = dict(op='cancelChild', request='cancel', run='r2')
    if fixed and name == 'singleIntent':
        cancel['notExecuted'] = True

    def state(executed, published):
        events = sent + [['cancelChild', 'r2', 'cancel']] * executed
        receipt = dict(cancel, work='ferry', root='g', session='g') if published else None
        return proof(events, 9 + int(executed and published), balance, blocked='unknown',
                     jobs=dict(r1='ready', r2='cancelled' if executed else 'ready'),
                     pending=[] if published else ['cancel'], cancel=receipt)

    # A temporary clock failure retains the retryable claim. A committed
    # cancellation can also be published by replay on the first candidate.
    published = fixed and expired
    executed = committed or name == 'validIntent'
    answered = published or executed
    return dict(case=name, cuts=cuts('journal/cancelChild' if committed else 'intent/after'),
                prior=state(committed, False), restore=UNKNOWN, after=state(committed, published),
                cancel=dict(cancel, token=False) if answered else EXPIRED, restore2=UNKNOWN,
                final=state(executed, answered), calls=[], auto=0)


def fingerprint_case(name, fixed):
    paid = ('lead', H.DECISIONS['ask'])
    events = prefix(paid) + [['reply', 'lead', ANSWER], reserve('answered')]
    prior = proof(events, 6, totals(paid, reserve='answered'), dialog=[ANSWER])
    after = dict(prior, state='cancelled', blocked=H.CLOSED)
    race = name == 'claimRace'
    # The first candidate appended a release before discovering the conflict
    # on the earlier paid step. Its work pointer and open receipt rolled back.
    leaked = name == 'oldReceipt' and not fixed
    released = events + [['release', 'lead']]
    if leaked:
        after.update(events=released, totals=totals(paid))
    final = after
    if race or leaked:
        final = dict(after, events=released, totals=totals(paid, ('inherited', QUESTION)))
        if race:
            final.update(linked=7, step='historical')
    row = dict(case=name, cuts=cuts('reserve'), prior=prior, after=after, final=final,
               cancel=dict(op='cancel', request='req-3', token=False), other=recover('brother', 1),
               dispatch=step('req-4', 4, 'waiting') if race or leaked else BUSY,
               calls=[LEAD] + [SIBLING] * (race or leaked), auto=0)
    if race:
        row['claim'] = CLOSED
    return row


def snapshot(events, linked, balance, **changes):
    row = dict(cursor=len(events), linked=linked, phase='ready', generation=1, owner=False,
               blocked=None, attempts=sum(kind == 'settle' for kind, _ in events),
               events=events, totals=balance, jobs={}, state='running', answers=[], stops=[])
    return dict(row, **changes)


def stopped(released, linked, *, active=0, wait=0, sibling=False):
    end = START + active
    events = [['start', START], ['reserve', START]] + [['release', end]] * released
    settled = [('sibling', QUESTION)] * sibling
    balance = totals(*settled, reserve=None if released else 'lead', active=active, wait=wait)
    return snapshot(events, 3 if linked else 1, balance, state='cancelled', stops=[end],
                    blocked='expired' if active >= ACTIVE or wait >= LIFE else H.CLOSED)


def single_case(hook, fixed):
    committed = hook == 'r4/release-after'
    start = stopped(hook != 'r4/closed', committed)
    receipt = RELEASED if committed or fixed else BUSY
    return dict(hook=hook, cuts=cuts('journal/reserve', hook), start=start, recover=CLOSED,
                replay=receipt, again=CLOSED, final=stopped(True, True) if fixed else start,
                receipt=receipt, automatic=0)


def closed_case(name, fixed):
    edited = name == 'after-handedit'
    sibling = edited or 'sibling' in name
    valid = name == 'closed-sibling'
    released = name.endswith('released')
    linked = fixed or valid
    wait = LIFE if name.endswith('lifetime') else int(valid)
    before = stopped(released, False, wait=wait, sibling=sibling)
    after = stopped(True, True, wait=wait, sibling=sibling) if linked else before
    restore = recover('req-2', 4, 'waiting') if valid else EXPIRED if wait == LIFE else CLOSED
    row = dict(probe=name, cuts=cuts('journal/reserve', 'r4/released' if released else 'r4/closed'),
               before=before, restore=restore, after=after, receipt=RELEASED if linked else BUSY,
               calls=[SIBLING] * sibling, automatic=0, revision=int(edited))
    if not edited:
        row.update(retry=CLOSE, reopened=after, replay=row['receipt'])
    return row


def reserved_case(name, fixed):
    active = int(name.split('-')[1])
    released = fixed or active < ACTIVE
    after = stopped(released, released, active=active)
    receipt = RELEASED if released else BUSY
    return dict(probe=name, cuts=cuts('journal/reserve'), cancel=CLOSE, after=after,
                receipt=receipt, restore=EXPIRED if active >= ACTIVE else CLOSED,
                reopened=after, replay=receipt, calls=[], automatic=0, revision=0)


def transient_reply(fixed):
    events = [[kind, START] for kind in ('start', 'reserve', 'sent', 'settle', 'reply')]
    before = snapshot(events, 4, totals(('lead', H.DECISIONS['ask'])),
                      state='waiting', owner=not fixed)
    linked = dict(before, linked=5, state='running', owner=True, generation=2, answers=['只写听说。'])
    return dict(probe='transient-reply', cuts=[], reply=EXPIRED, failed=True, before=before,
                restore=recover('req-3', 5) if fixed else BUSY, after=linked if fixed else before,
                replay=step('pending-reply', 5) if fixed else BUSY, retry=recover('req-4', 5),
                reopened=dict(linked, generation=2 + fixed), calls=[LEAD], automatic=0, revision=0)


def unknown_case(name, fixed):
    active = int(name.split('-')[1])
    linked = fixed or active >= ACTIVE
    events = [[k, START] for k in ('start', 'reserve', 'sent', 'settle', 'reserve', 'sent')]
    balance = totals(('first', READER), unknown='reader', active=active)
    before = snapshot(events + [['cancelChild', START]], 6, balance, phase='unknown',
                      blocked='unknown', jobs=dict(r1='cancelled'))
    control = dict(work='ferry', request='two', root='g', session='g', op='cancelChild', run='r1')
    replayed = dict(before, linked=7)
    return dict(probe=name, cuts=cuts('journal/cancelChild'), before=before, restore=UNKNOWN,
                after=replayed if linked else before, control=control if linked else None,
                replay=CHILD, replayed=replayed, calls=[], automatic=0, revision=0)


def flight_case(name):
    op = name.split('-')[1]
    events = [[k, START] for k in ('start', 'reserve', 'sent', 'settle', 'reserve', 'sent')]
    events.append(['cancelChild', START + 12])
    # Only branch cancellation clears the in-process owner immediately.
    # The other controls invalidate execution and reopening clears the owner.
    closed = snapshot(events, 7, totals(('first', READER), unknown='reader', active=17),
                      phase='unknown', blocked='unknown', generation=0, owner=op != 'cancel',
                      jobs=dict(r1='cancelled'), state='cancelled', stops=[START + 17])
    # The corrected branch starts at closure and runs until the late arrival.
    active = 17 + 55000 * (op == 'correct')
    after = dict(closed, cursor=8, events=events + [['late', START + 17 + 55000]],
                 totals=totals(('first', READER), unknown='reader', active=active))
    control = dict(op=op, request='off' if op == 'disable' else 'req-2', token=False)
    return dict(probe=name, cuts=[], cancelChild=CHILD, control=control, closed=closed,
                flight=CLOSED, after=after, reopened=dict(after, owner=False),
                calls=[dict(session='g', run='r1')], automatic=0, revision=0)


def verify(ledger, boundaries, single, fixed: bool):
    """Require exactly one complete record for every registered review sequence."""
    assert type(fixed) is bool
    accounts = [
        *(reply_case(n, fixed) for n in ('validDialog', 'validNormal', 'introFp')),
        *(cancellation_case(n, fixed) for n in ('singleIntent', 'singleEvent',
                                               'validIntent', 'clockIntent')),
        *(fingerprint_case(n, fixed) for n in ('oldReceipt', 'freshReceipt', 'claimRace')),
    ]
    edges = [
        *(reserved_case(f'reserved-{n}', fixed) for n in (ACTIVE - 1, ACTIVE, LIFE)),
        *(unknown_case(f'unknown-{n}', fixed) for n in (1, ACTIVE)),
        transient_reply(fixed),
        *(closed_case(n, fixed) for n in ('closed-alone', 'closed-alone-released', 'closed-sibling',
                                         'closed-sibling-lifetime', 'after-handedit')),
        *(flight_case('inflight-' + op) for op in ('cancel', 'stop', 'disable', 'revoke', 'correct')),
    ]
    alone = [single_case('r4/' + n, fixed)
             for n in ('closed', 'released', 'release-before', 'release-after')]
    for field, rows, expected in [('case', ledger, accounts), ('probe', boundaries, edges),
                                  ('hook', single, alone)]:
        by_name = {row[field]: row for row in rows}
        assert len(by_name) == len(rows) == len(expected), field
        assert set(by_name) == {row[field] for row in expected}, field
        for row in expected:
            name = row[field]
            H.equal(by_name[name], row, name)
    records = ledger + boundaries + single
    return dict(records=len(records), kills=sum(len(r['cuts']) for r in records))
