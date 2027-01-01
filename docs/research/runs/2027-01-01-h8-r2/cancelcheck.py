"""Reconstruct cancellation receipts, clocks, grants and charges without Dart."""
from copy import deepcopy
from functools import lru_cache
import hashlib
import json
from pathlib import Path
import runpy
from types import SimpleNamespace


if not __debug__:
    raise RuntimeError('Assertions are required')

HERE = Path(__file__).resolve().parent
PLAN = json.loads((HERE / 'cases.json').read_text(encoding='utf-8'))
COMPARABLE = list(PLAN['cancel'])
EXTRA = [key for key in PLAN['afterOnly'] if key != 'X04']
assert COMPARABLE == [f'C{i:02}' for i in range(1, 13)] + [f'D{i:02}' for i in range(1, 7)]
assert EXTRA == ['X01', 'X02', 'X03']
OK, CONFLICT, INVALID = 'cancelChild', 'request_conflict', 'draft_conflict'
RECEIPT = dict(work='ferry', request='branch', root='g', op=OK, session='g', run='r1')
NORMAL = {'C01', 'C10', 'C11', 'C12'}
UNCOMMITTED = {'C02', 'D02', 'X01', 'X02'}
CORRECT_FIRST = {'C07', 'D04'}
DOUBLE_BLOCKED = {'D01', 'D03', 'D05'}


@lru_cache(maxsize=1)
def ledger():
    """Rebuild the exact UTF-16 input and settled output for each action."""
    file = HERE.parent / '2026-12-31-h83/verify.py'
    assert hashlib.sha256(file.read_bytes()).hexdigest() == (
        '1eac41defcf1122cc9679041ccf8fe13e154c9f608ecd8a541ecfe4df813de89')
    h = SimpleNamespace(**runpy.run_path(str(file)))
    session = dict(target=1, permission=1, observer=None,
                   instruction='核实姓名，只据授权材料拟稿。', grants=['read', 'edit', 'delegate'])
    catalog = [h.location(h.prose(2, 'v2', h.PLAN['first']))]
    task = h.make_task(session, catalog, False)
    lead = dict(task, scope=dict(kind='prose', first=2, last=2, until=100))
    blind = dict(h.make_task(session, [], True), scope=h.EMPTY_SCOPE)
    new = dict(session, target=2, grants=[], instruction=h.PLAN['correction'])
    corrected = dict(h.make_task(new, [], False), scope=h.EMPTY_SCOPE)

    def spawn(key):
        args = dict(key=key, mode='fresh', question='哪一处动静最易泄露身份？', purpose='决定是否保留节奏',
                    deliverable='observation', until=101, stop='找到直接依据或说明缺口', refs=[], preset=None)
        return dict(kind='delegate', name='spawn', args=args)

    history = [dict(decision=spawn('reader'), observation=dict(run='r1'))]
    ask = dict(kind='ask', text='如何写这句？')
    report = dict(kind='report', text='保留姓名，只写听说。', refs=[], counterRefs=[], gaps=[])

    def cost(view, response, n, seen=()):
        remaining = dict(tools=12 - n, decisions=10 - n, readUnitsPerQuery=4096, time=60000)
        size = h.wire_units(view, seen, remaining, view is blind)
        return (size + 4 * 2048, size + 4 * h.units(h.encode(response)))

    return dict(schedule=cost(task, spawn('reader'), 0),
                other=cost(task, spawn('other'), 1, history),
                advance=cost(lead, ask, 1, history),
                correct=cost(corrected, ask, 0),
                reader=cost(blind, report, 1), second=cost(blind, report, 2))


def cuts(case):
    points = []
    if case[0] in 'DX':
        points.append('reserve' if case == 'D06' else 'event/reserve')
    if case in EXTRA:
        points.append(PLAN['afterOnly'][case])
    elif case not in NORMAL:
        points.append('event/cancelChild' if case in UNCOMMITTED else 'journal/cancelChild')
    if case in ('C08', 'D05'):
        points.append('link')
    return [dict(hook=p, exit=-9) for p in points]


def snapshot(case, phase, fixed):
    """Replay one durable prefix. Cursor and receipt publication are separate."""
    costs = ledger()
    prior, final = phase == 'prior', phase == 'final'
    linked = phase in ('linked', 'final')
    direct = phase == 'directState'
    cancelled = not prior and (case not in UNCOMMITTED or final)
    later = case[0] in 'DX'
    stuck = not fixed and case in DOUBLE_BLOCKED
    early = case in CORRECT_FIRST
    corrected = linked and early or final and later and not stuck
    release = case == 'D06' and not prior
    inflight = case == 'C11'
    events = ['start', 'reserve', 'sent', 'settle']
    attempts = [['lead', costs['schedule'][0]]]
    paid = costs['schedule'][1]
    requests, reserved, unknown = 1, 0, 0
    reader = None
    generation = int(later) + int(release)
    owner = False
    jobs = dict(r1='cancelled' if cancelled else 'ready')

    if case == 'C12':
        events += ['reserve', 'sent', 'settle']
        attempts.append(['lead', costs['other'][0]])
        paid += costs['other'][1]
        requests += 1
        jobs['r2'] = 'received' if final else 'ready'
    if case == 'D06' or inflight:
        attempts.append(['r1', costs['reader'][0]])
        events.append('reserve')
        reader = 'reserved'
        if release:
            events.append('release')
            reader = 'released'
        elif inflight:
            events.append('sent')
            requests += 1
            unknown = costs['reader'][0]
        else:
            requests += 1
            reserved = costs['reader'][0]
    elif later:
        # A preclaim is not a charged reservation. Its negative receipt must
        # survive the second cut as soon as the cancel intent is durable.
        retired = (not prior and fixed and case != 'X01') or (linked and case in UNCOMMITTED)
        reader = 'notExecuted' if retired else 'pending'
    if cancelled:
        events.append(OK)
    if inflight:
        events.append('late')

    # A committed cancellation can be linked without publishing a receipt
    # on R1. A successful command with the same number may belong elsewhere.
    published = case in NORMAL or (cancelled and (fixed and (direct or linked)
                                                  or final and case in UNCOMMITTED))
    receipt = dict(RECEIPT) if published else None
    branch = None
    if fixed and not published and not prior and (case != 'X01' or final):
        branch = 'pending'
    if linked and not fixed:
        if case == 'C04':
            branch = 'ready'
        if case == 'C05':
            receipt = dict(work='ferry', request='branch', root='branch', op='start', session='branch')
        if case == 'C09':
            receipt = dict(RECEIPT, root='h', session='h')
    if linked and not early and not inflight:
        generation += 1
        owner = not final
    state, result = 'cancelled' if corrected else 'running', 'unknown' if inflight else 'ready'
    if final and case == 'C12':
        events += ['reserve', 'sent', 'settle', 'received']
        attempts.append(['r2', costs['second'][0]])
        paid += costs['second'][1]
        requests += 1
    if final and (case == 'C03' and not fixed or later and not stuck):
        requests += 1
        if early:
            # The new session pays from the same goal. Its events do not
            # belong to the cancelled session's transcript.
            paid += costs['correct'][1]
        else:
            events += ['reserve', 'sent', 'settle']
            attempts.append(['lead', costs['advance'][0]])
            paid += costs['advance'][1]
            result = 'waiting'
            if later:
                generation += 1
            else:
                state, branch = 'waiting', 'waiting'
    ahead = inflight or (cancelled and not published and (not linked or early))
    return dict(events=events, cancelled=[['r1', 'branch']] if cancelled else [],
                linked=len(events) - int(ahead), generation=generation, owner=owner,
                jobs=jobs, consumed=[], phase=result,
                totals=dict(activeMs=0, waitMs=0, paid=paid, reserved=reserved, unknownCost=unknown,
                            requests=requests, feeLeft=245760 - paid - reserved - unknown),
                state=state, receipt=receipt, match=published, branchStep=branch, reader=reader,
                attempts=attempts)

def expected(case, sample, fixed):
    later = case[0] in 'DX'
    stuck = not fixed and case in DOUBLE_BLOCKED
    early = case in CORRECT_FIRST
    recover = INVALID if early else 'unknown' if case == 'C11' else 'ready'
    retry = OK
    if not fixed and case not in NORMAL | UNCOMMITTED:
        retry = CONFLICT if case in ('C04', 'C05', 'C09') else INVALID
    calls = []
    row = dict(id=case, sample=sample, cuts=cuts(case), recover=recover, retry=retry, repeat=retry,
               calls=calls, automatic=0, revision=int(case == 'C10'),
               target=1 + int(early or later and not stuck),
               headsPreserved=True, coveragePreserved=True, drafts=0)
    for stage in ['before', 'linked', 'final']:
        row[stage] = snapshot(case, stage, fixed)
    if case in NORMAL:
        row['response'] = OK
    if case == 'C10':
        row.update(reverse={'task-reader': CONFLICT, 'g': CONFLICT, 'req-1': CONFLICT},
                   unaffected='ready')
    if case == 'C11':
        row.update(late=INVALID)
        calls.append(dict(session='g', run='r1'))
    if case == 'C12':
        row['other'] = 'ready'
        calls.append(dict(session='g', run='r2'))
    if case == 'C04':
        row.update(answer=CONFLICT if fixed else 'ready', answers=int(not fixed))
        calls.append(dict(session='h', run='lead'))
    if case == 'C05':
        row.update(start=CONFLICT if fixed else 'start', goals=1 + int(not fixed))
    if case == 'C09':
        row['foreign'] = (dict(run=CONFLICT, session=CONFLICT, target=CONFLICT) if fixed
                          else dict(run=INVALID, session=INVALID, target=OK))
        row['otherChild'] = 'ready' if fixed else 'cancelled'
    if case in ('C06', 'D03'):
        row.update(direct=retry, directState=snapshot(case, 'directState', fixed))
    if early:
        row['correct'] = 'correct'
    if case in ('C01', 'C02', 'C03'):
        row['step'] = CONFLICT
        if not fixed and case == 'C03':
            row.update(step='waiting', repeat=CONFLICT)
            calls.append(dict(session='g', run='lead'))
    if later:
        row['prior'] = snapshot(case, 'prior', fixed)
        if case == 'D06':
            row.update(occupied='checkpoint_busy', release='ready', reader='released')
        else:
            row['reader'] = 'notExecuted' if fixed or case == 'D02' else 'checkpoint_busy'
        if case == 'X02':
            row['pendingCollision'] = CONFLICT
        if stuck:
            row.update(step='checkpoint_conflict', again='checkpoint_conflict', correct='checkpoint_conflict')
        else:
            row.update(step='waiting', again='waiting', correct='correct')
            calls.append(dict(session='fix' if early else 'g', run='lead'))
    return row


def encode(row):
    return json.dumps(row, sort_keys=True, ensure_ascii=False, allow_nan=False, separators=(',', ':'))


def verify(rows, fixed: bool):
    cases = COMPARABLE + (EXTRA if fixed else [])
    assert type(fixed) is bool and len(rows) == 3 * len(cases)
    for index, row in enumerate(rows):
        sample, n = divmod(index, len(cases))
        want = expected(cases[n], sample, fixed)
        assert encode(row) == encode(want), (cases[n], sample, [
            k for k in row.keys() | want.keys()
            if k not in row or k not in want or encode(row[k]) != encode(want[k])])
    return dict(rows=len(rows), kills=sum(len(r['cuts']) for r in rows),
                orphaned=sum(not r['final']['match'] for r in rows),
                blocked=sum(r.get('step') == 'checkpoint_conflict' for r in rows),
                releases=sum(r['final']['events'].count('release') for r in rows),
                unknown=sum(r['final']['totals']['unknownCost'] != 0 for r in rows),
                automatic=sum(r['automatic'] for r in rows))


def tamper(rows):
    """Each independent mutation is applied to all three trials of a case."""
    verify(rows, True)
    changes = [
        ('C01', 'final.receipt.session', 'new'), ('C01', 'repeat', INVALID),
        ('C02', 'before.jobs.r1', 'cancelled'), ('C02', 'step', 'waiting'),
        ('C03', 'retry', INVALID), ('C03', 'step', 'waiting'),
        ('C03', 'before.linked', 5), ('C03', 'final.match', False),
        ('C04', 'answer', 'ready'), ('C04', 'answers', 1),
        ('C05', 'goals', 2), ('C05', 'final.receipt.op', 'start'),
        ('C06', 'direct', INVALID), ('C06', 'directState.owner', True),
        ('C07', 'linked.state', 'running'), ('C07', 'recover', 'ready'),
        ('C08', 'cuts.1.exit', 0), ('C08', 'linked.generation', 2),
        ('C09', 'foreign.target', OK), ('C09', 'otherChild', 'cancelled'),
        ('C10', 'reverse.req-1', OK), ('C10', 'unaffected', 'cancelled'),
        ('C11', 'final.totals.unknownCost', 0), ('C11', 'final.consumed', ['r1']),
        ('C12', 'final.jobs.r2', 'cancelled'), ('C12', 'final.attempts.2.1', 0),
        ('D01', 'before.reader', 'pending'), ('D01', 'step', 'checkpoint_conflict'),
        ('D01', 'again', 'checkpoint_conflict'), ('D01', 'correct', 'checkpoint_conflict'),
        ('D02', 'reader', 'released'), ('D02', 'before.totals.reserved', 1),
        ('D03', 'directState.receipt.request', 'reader'), ('D03', 'final.branchStep', 'pending'),
        ('D04', 'calls.0.session', 'g'), ('D04', 'target', 3),
        ('D05', 'cuts.2.hook', 'reserve'), ('D05', 'final.generation', 4),
        ('D06', 'release', INVALID), ('D06', 'prior.totals.reserved', 0),
        ('D06', 'reader', 'notExecuted'), ('D06', 'final.totals.paid', 0),
        ('X01', 'before.reader', 'notExecuted'), ('X01', 'before.branchStep', 'pending'),
        ('X02', 'pendingCollision', 'start'), ('X02', 'before.reader', 'pending'),
        ('X03', 'before.branchStep', None), ('X03', 'before.receipt', RECEIPT),
        ('X03', 'automatic', 1), ('X03', 'headsPreserved', 1),
    ]
    for case, path, mutation in changes:
        altered = deepcopy(rows)
        for row in altered:
            if row['id'] != case:
                continue
            obj = row
            *parts, key = path.split('.')
            for part in parts:
                obj = obj[int(part) if isinstance(obj, list) else part]
            if isinstance(obj, list):
                key = int(key)
            assert encode(obj[key]) != encode(mutation), (case, path)
            obj[key] = mutation
        try:
            verify(altered, True)
        except AssertionError:
            continue
        raise AssertionError((case, path, 'mutation accepted'))
    return len(changes)
