"""Independent T01–T12 reducer for deadlines, actual entry and restart accounting."""
from copy import deepcopy
from functools import lru_cache
import hashlib
import json
from pathlib import Path
import runpy
from types import SimpleNamespace


if not __debug__:
    raise RuntimeError('Assertions must be enabled')

HERE = Path(__file__).resolve().parent
PLAN = json.loads((HERE / 'cases.json').read_bytes())
CASES = PLAN['time']
assert list(CASES) == [f'T{i:02}' for i in range(1, 13)]
LIMIT = PLAN['limits']
START, DEADLINE, FEE = 1000, LIMIT['activeMs'], LIMIT['fee']


@lru_cache(maxsize=1)
def wire_helpers():
    # Use the original synthetic work, task schema and UTF-16 wire measure.
    src = HERE.parent / '2026-12-31-h83/verify.py'
    assert hashlib.sha256(src.read_bytes()).hexdigest() == (
        '1eac41defcf1122cc9679041ccf8fe13e154c9f608ecd8a541ecfe4df813de89')
    return SimpleNamespace(**runpy.run_path(str(src)))


@lru_cache(maxsize=None)
def costs(left, waiting_branch=False):
    h = wire_helpers()
    instruction = '核实姓名，只据授权材料拟稿。'
    if waiting_branch:
        instruction += '\n补充：补充说明。'
    session = dict(target=1, permission=1, grants=['read', 'edit'],
                   observer=None, instruction=instruction)
    catalog = [h.location(h.prose(2, 'v2', h.PLAN['first']))]
    task = h.make_task(session, catalog, False)
    scope = dict(kind='prose', first=2, last=2, until=100)
    tail = dict(tools=12, decisions=10, readUnitsPerQuery=4096, time=left)
    inner = h.wire_units(dict(task, scope=scope), [], tail, False)
    ask = dict(kind='ask', text='保留信封状态吗？' if waiting_branch else '如何写这句？')
    return inner, inner + 4 * 2048, inner + 4 * h.units(h.encode(ask)), tail


def ledger(active, wait=0, paid=0, count=0, reserved=0, unknown=0):
    return dict(activeMs=active, waitMs=wait, paid=paid, requests=count, reserved=reserved,
                unknownCost=unknown, feeLeft=FEE - paid - reserved - unknown)


def expected(n, sample, fixed):
    # Derive elapsed time by summing the intervals, not the host's timer.
    # T05 closed c at creation, T09 closed c a millisecond later and
    # paused b immediately after its ask. h has a separate goal budget.
    starts = dict(g=START)
    if n != 1:
        starts['b'] = {6: 1003, 7: 1002, 8: 1001}.get(n, START)
    if n in (4, 5, 9):
        starts['c'] = START
    if n == 9:
        starts['h'] = START + 1

    def active(t):
        value = t - START
        if n not in (1, 9):
            value += t - starts['b']
        if n == 4:
            value += t - starts['c']
        return value + int(n == 9)

    at = {1: 180998, 4: 60999, 6: 91000, 7: 91000, 8: 91000, 9: 180997}.get(n, 90999)
    attempted = at + {4: 2, 11: 0, 12: -1}.get(n, 1)
    settled_at = max(at, attempted + int(n == 11))
    wait = n == 9
    paid = costs(LIMIT['singleMs'], True)[2] if wait else 0
    before = ledger(active(at), at - START if wait else 0, paid, int(wait))
    left = min(LIMIT['singleMs'], START + LIMIT['goalMs'] - at, DEADLINE - active(at))
    assert 0 < left <= 3
    size, charge, actual, tail = costs(left)
    reserve = dict(inner=size, charge=charge, at=at, until=at + left, remaining=tail)

    # The pre-fix host checked the shared deadline one read too early.
    # For R2 enumerate the few remaining ticks, including the exact limit.
    sent = n != 10 or not fixed
    read = 1 if n == 2 else 2
    valid = at <= attempted < at + left and active(attempted) < DEADLINE
    entered = valid if fixed else n not in (2, 10) and at <= attempted < at + left
    accepted = entered and active(settled_at) < DEADLINE
    timers = []
    if entered:
        remaining = range(attempted, at + left)
        timers.append(sum(not fixed or active(t) < DEADLINE for t in remaining))
    events = [['start', START], ['reserve', at]]
    if sent:
        events.append(['sent', attempted if n == 10 else at])
    if entered:
        events.append(['settle' if accepted else 'late', settled_at])
    totals = ledger(active(settled_at), settled_at - START if wait else 0,
                    paid + actual * int(accepted), 1 + int(wait),
                    0 if sent else charge, charge if sent and not accepted else 0)
    row = dict(id=f'T{n:02}', sample=sample, starts=starts, hook='reserve' if n == 10 else 'sent',
               changedAtRead=read, beforeAt=at, before=before, at=attempted if n == 12 else settled_at,
               entries=[dict(tick=attempted, activeMs=active(attempted))] if entered else [],
               timeoutMs=timers, outcome='waiting' if accepted else 'expired',
               replay='waiting' if accepted else 'checkpoint_busy', events=events,
               reservation=reserve, linked=4 if accepted else 2 if n == 10 else 3,
               generation=1, phase='waiting' if accepted else 'unknown' if sent else 'ready',
               attempts=int(accepted), owner=False, blocked=None if accepted else 'unknown' if sent else 'expired',
               totals=totals, afterReplay=totals, replayedCursor=len(events),
               automatic=0, revision=0, drafts=0)
    if wait:
        row['other'] = ledger(settled_at - starts['h'])
    return row


def verify(rows, fixed: bool):
    assert type(fixed) is bool and len(rows) == len(CASES) * PLAN['rounds']
    encode = wire_helpers().encode
    for i, row in enumerate(rows):
        sample, index = divmod(i, len(CASES))
        want = expected(index + 1, sample, fixed)
        assert encode(row) == encode(want), (want['id'], sample, 'clock proof mismatch',
            [k for k in set(row) | set(want) if k not in row or k not in want or encode(row[k]) != encode(want[k])])
    over = [r['id'] for r in rows for call in r['entries'] if call['activeMs'] >= DEADLINE]
    assert over == ([] if fixed else ['T03', 'T04', 'T05', 'T07'] * PLAN['rounds'])
    return dict(records=len(rows), calls=sum(len(r['entries']) for r in rows),
                overruns=len(over), late=sum(r['events'][-1][0] == 'late' for r in rows),
                unknown=sum(r['phase'] == 'unknown' for r in rows))


def tamper(rows):
    """Alter all three replicas together, including effects invisible in the return code."""
    verify(rows, True)
    patches = [
        (1, ('entries',), []), (1, ('timeoutMs',), [0]),
        (2, ('changedAtRead',), 2), (2, ('totals', 'unknownCost'), 0),
        (3, ('entries',), [dict(tick=91000, activeMs=180000)]),
        (3, ('afterReplay', 'requests'), 2), (3, ('events', 2, 0), 'late'),
        (4, ('totals', 'activeMs'), DEADLINE), (4, ('reservation', 'charge'), 0),
        (5, ('starts', 'c'), 1001), (5, ('blocked',), None),
        (6, ('timeoutMs',), [2]), (6, ('totals', 'activeMs'), DEADLINE),
        (7, ('outcome',), 'waiting'), (7, ('afterReplay', 'feeLeft'), FEE),
        (8, ('entries',), [dict(tick=91001, activeMs=180001)]),
        (9, ('other', 'requests'), 1), (9, ('before', 'waitMs'), 0),
        (9, ('entries', 0, 'activeMs'), 179998),
        (10, ('phase',), 'unknown'), (10, ('totals', 'reserved'), 0),
        (10, ('events', 1, 0), 'sent'), (11, ('timeoutMs',), [2]),
        (11, ('events', 3, 0), 'settle'), (11, ('entries',), []),
        (12, ('at',), 90999), (12, ('automatic',), 1),
    ]
    for number, path, replacement in patches:
        copy = deepcopy(rows)
        for r in copy:
            if r['id'] == f'T{number:02}':
                item = r
                for field in path[:-1]:
                    item = item[field]
                assert item[path[-1]] != replacement
                item[path[-1]] = replacement
        try:
            verify(copy, True)
        except AssertionError:
            continue
        raise AssertionError((number, path, 'mutation accepted'))
    return len(patches)
