"""Reconstruct C and X07–08 without a Dart runtime or a live library."""
from copy import deepcopy
from functools import lru_cache
import hashlib
import json
from pathlib import Path
import runpy
from types import SimpleNamespace


if not __debug__:
    raise RuntimeError('Enable assertions')

HERE = Path(__file__).resolve().parent
PLAN = json.loads((HERE / 'cases.json').read_bytes())
LIMIT = PLAN['limits']
START, CALL, CAP = 1000, LIMIT['singleMs'], LIMIT['activeMs']
END = START + LIMIT['goalMs']
ASK = dict(kind='ask', text='留吗？')
BAD = dict(kind='noSuchDecision')


def encode(data):
    return json.dumps(data, ensure_ascii=False, sort_keys=True, separators=(',', ':'), allow_nan=False)


@lru_cache(maxsize=1)
def wire():
    src = HERE.parent / '2026-12-31-h83/verify.py'
    assert hashlib.sha256(src.read_bytes()).hexdigest() == (
        '1eac41defcf1122cc9679041ccf8fe13e154c9f608ecd8a541ecfe4df813de89')
    return SimpleNamespace(**runpy.run_path(str(src)))


@lru_cache(maxsize=None)
def reservation(at, left, secondary=False):
    h = wire()
    instruction = '核实姓名，只据授权材料拟稿。' + ('\n补充：补充说明。' if secondary else '')
    session = dict(target=1, permission=1, grants=['read', 'edit'],
                   observer=None, instruction=instruction)
    catalog = [h.location(h.prose(2, 'v2', h.PLAN['first']))]
    task = h.make_task(session, catalog, False)
    scope = dict(kind='prose', first=2, last=2, until=100)
    tail = dict(tools=12, decisions=10, readUnitsPerQuery=4096, time=left)
    inner = h.wire_units(dict(task, scope=scope), [], tail, False)
    return dict(inner=inner, charge=inner + 4 * 2048, at=at, until=at + left, remaining=tail)


def ledger(active, wait, paid, count, unknown=0):
    return dict(activeMs=active, waitMs=wait, paid=paid, requests=count, reserved=0,
                unknownCost=unknown, feeLeft=LIMIT['fee'] - paid - unknown)


def expected(case, sample, fixed):
    spec = PLAN['time'].get(case) or PLAN['afterOnly'][case]
    parts = spec.split('/')
    day = 'life' in parts
    dual = ('active' in parts or case in ('C19', 'C20', 'C21', 'X08'))
    cut = case in ('C25', 'C26', 'C27', 'C28', 'X07', 'X08')
    fault = spec if spec in ('regress', 'boot', 'unreadable') else None
    crossed = case in ('C19', 'C20')
    response = BAD if 'invalid' in parts else ASK
    out = wire().units(encode(response))
    starts = {'g': START}
    actor = 'b' if day else 'g'
    if day:
        starts['b'] = END - 1000
    if dual:
        starts['b'] = START + int(case == 'C21')
    entry = ((START + CAP // 2 - (2 if parts[0] == 'active' else 1))
             if dual else starts[actor])

    # One branch remains in a committed wait while b acts near 24 hours.
    # At the shared limit the two branches spend one millisecond each.
    def active(t):
        return t - starts[actor] + (t - starts['b'] if dual else 0)

    def waiting(t):
        return t - START if day else 0

    prior_fee = (reservation(START, CALL)['inner'] +
                 4 * wire().units(encode(dict(kind='ask', text='如何写这句？')))) if day else 0
    before = ledger(active(entry), waiting(entry), prior_fee, int(day))
    left = min(CALL, END - entry, CAP - active(entry))
    assert left > 0
    hold = reservation(entry, left, day)

    # Adjudication time and observation time differ when a process dies
    # after a committed ask. The latter never changes the historical price.
    trigger = 'return'
    tick = changed = entry
    cuts = []
    if cut:
        trigger = 'result/validated' if case == 'X07' else 'journal/settle'
        cuts.append(dict(hook=trigger, exit=-9))
        if case == 'X08':
            cuts.append(dict(hook='expired/pointer', exit=-9))
        changed = {'C25': entry + CALL + 1, 'C26': END, 'C27': entry + 2,
                   'X08': entry + 2}.get(case, entry)
    elif crossed or fault:
        if fixed:
            trigger = 'result/prepare' if case == 'C19' else 'result/check'
        else:
            trigger = 'read/5' if case == 'C19' else 'read/6'
        tick = changed = entry + int(crossed) - int(fault == 'regress')
    else:
        offset = {'before': -1, 'equal': 0, 'after': 1}.get(parts[1], 0) if len(parts) > 1 else 0
        tick = changed = (START + CAP // 2 if dual else hold['until']) + offset

    admissible = not fault and tick < min(END, hold['until']) and active(tick) < CAP
    if case == 'X07' or fault:
        kind = 'sent'
    elif admissible:
        kind = 'invalid' if response == BAD else 'settle'
    else:
        kind = 'late'
    # R2 checked the shared clock before its final event timestamp. Its
    # earlier guard could fail with only sent, or a later bare tick could
    # write a result even on the limit or after an injected boot change.
    if not fixed and case in ('C20', 'C23'):
        kind = 'settle'
    if not fixed and case == 'C19':
        kind = 'sent'

    now = max(changed, entry)
    events = [['start', starts[actor]], ['reserve', entry], ['sent', entry]]
    if kind != 'sent':
        events.append([kind, tick])
    paid = kind in ('settle', 'invalid')
    attempts = [[kind, out]] if paid else []
    cost = hold['inner'] + 4 * out if paid else 0
    # The main branch waits immediately after its ask. Its active sibling
    # continues to spend time until observation (C27 and X08).
    paused = now - tick if kind == 'settle' else 0
    total = ledger(active(now) - paused, waiting(now) + paused,
                   prior_fee + cost, int(day) + 1, 0 if paid else hold['charge'])
    phase = 'unknown' if not paid else 'failed' if kind == 'invalid' else 'waiting'
    blocked = ('unknown' if not paid else 'expired'
               if now >= END or total['activeMs'] >= CAP else None)
    initial = dict(phase=phase, blocked=blocked, cursor=len(events), linked=3,
                   totals=total, generation=1, owner=False, empty=True, floor=entry)
    final = initial.copy()
    ordinary = dict(phase='waiting', request='try', cursor=4, released=False, token=True)
    issued = dict(error='checkpoint_busy')
    if cut:
        if case == 'C25':
            post = dict(phase='waiting', op='recover', request='post', cursor=4, token=True)
            final.update(generation=2)
        elif case == 'C28':
            post = dict(error='draft_conflict')
            final.update(blocked='draft_conflict')
        else:
            post = dict(error=blocked)
        outcome = dict(interrupted=trigger, post=post)
    else:
        outcome = (dict(error='expired') if not admissible else
                   dict(invalid='未知决定') if kind == 'invalid' else ordinary)

    if paid and (fixed or admissible and (not cut or case == 'C25')):
        final.update(linked=4, floor=now)
        if kind == 'invalid' or cut and case != 'C25':
            if fixed:
                issued = dict(phase=phase, request='try', historical=True, cursor=4,
                              released=False, kind=kind, token=False)
        else:
            issued = ordinary
    final['empty'] = 'error' in issued
    row = dict(id=case, sample=sample, cuts=cuts, starts=starts, before=before, entries=[entry],
               trigger=trigger, changedAt=changed, returnedAt=tick if trigger == 'return' else entry,
               fault=fault, decision=response, outcome=outcome, events=events, reserve=hold,
               attempts=attempts, priorReplay=final, replay=issued,
               conflict=dict(error='request_conflict'), second=issued, after=final,
               automatic=0, revision=0, drafts=0, goal='revoke' if case == 'C28' else 'active')
    if kind == 'late':
        row['lateOutput'] = out
    if cut:
        row['beforeRetry'] = initial
    return row


def verify(rows, fixed):
    cases = list(PLAN['time']) + (['X07', 'X08'] if fixed else [])
    assert type(fixed) is bool and len(rows) == len(cases) * PLAN['rounds']
    for i, row in enumerate(rows):
        sample, offset = divmod(i, len(cases))
        want = expected(cases[offset], sample, fixed)
        assert encode(row) == encode(want), (want['id'], sample, 'time mismatch',
            [k for k in set(row) | set(want)
             if k not in row or k not in want or encode(row[k]) != encode(want[k])])
    return dict(records=len(rows), kills=sum(len(r['cuts']) for r in rows),
                late=sum(r['events'][-1][0] == 'late' for r in rows),
                unknown=sum(r['after']['phase'] == 'unknown' for r in rows),
                history=sum(r['second'].get('historical', False) for r in rows),
                paidUnresolved=sum(bool(r['attempts']) and r['after']['empty'] for r in rows))


def negative(rows):
    """Mutate all three replicas, even when the response status would agree."""
    verify(rows, True)
    patches = [
        ('C01', ('events', 3, 1), 61000), ('C02', ('after', 'empty'), True),
        ('C03', ('after', 'totals', 'unknownCost'), 0), ('C04', ('lateOutput',), 27),
        ('C05', ('entries',), []), ('C06', ('after', 'linked'), 4),
        ('C07', ('after', 'totals', 'activeMs'), 179999), ('C08', ('after', 'totals', 'paid'), 0),
        ('C09', ('events', 3, 0), 'settle'), ('C10', ('attempts',), [['invalid', 25]]),
        ('C11', ('after', 'phase'), 'waiting'), ('C12', ('outcome', 'error'), 'unknown'),
        ('C13', ('starts', 'b'), START), ('C14', ('second', 'token'), True),
        ('C15', ('reserve', 'until'), END + 1), ('C16', ('after', 'totals', 'requests'), 0),
        ('C17', ('after', 'totals', 'waitMs'), 0), ('C18', ('after', 'totals', 'paid'), 0),
        ('C19', ('trigger',), 'result/check'), ('C20', ('returnedAt',), 91000),
        ('C21', ('starts', 'b'), START), ('C22', ('fault',), None),
        ('C23', ('events', 2, 0), 'settle'), ('C24', ('after', 'totals', 'feeLeft'), 245760),
        ('C25', ('after', 'generation'), 1), ('C26', ('replay', 'historical'), False),
        ('C27', ('after', 'floor'), 90999), ('C28', ('drafts',), 1),
        ('X07', ('cuts', 0, 'exit'), 0), ('X08', ('beforeRetry', 'linked'), 4),
    ]
    for case, path, replacement in patches:
        copy = deepcopy(rows)
        for r in copy:
            if r['id'] == case:
                target = r
                for key in path[:-1]:
                    target = target[key]
                assert target[path[-1]] != replacement
                target[path[-1]] = replacement
        try:
            verify(copy, True)
        except AssertionError:
            continue
        raise AssertionError((case, path, 'mutation accepted'))
    return len(patches)
