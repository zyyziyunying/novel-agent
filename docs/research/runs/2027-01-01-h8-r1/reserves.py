"""Rebuild synthetic command charges, interruption order and receipt ownership."""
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
CASES = json.loads((HERE / 'cases.json').read_text(encoding='utf-8'))['reserves']
assert list(CASES) == [f'R{i:02}' for i in range(1, 11)]
MAX_OUT, FEE, MAX_STEPS = 2048, 245760, 32
QUESTION = '请只核对已授权材料。'


@lru_cache(maxsize=1)
def wire_helpers():
    src = HERE.parent / '2026-12-31-h83/verify.py'
    assert hashlib.sha256(src.read_bytes()).hexdigest() == (
        '1eac41defcf1122cc9679041ccf8fe13e154c9f608ecd8a541ecfe4df813de89')
    return SimpleNamespace(**runpy.run_path(str(src)))


def size(target, left, history=(), *, search=False):
    h = wire_helpers()
    rights = ['read', 'edit', 'delegate'] if search else []
    instruction = '核实并保留姓名，只据授权材料拟稿。' if search else QUESTION
    task = dict(instruction=instruction, grants=rights, observer=None, target=target, permission=1)
    scope = dict(kind='prose', first=2, last=2, until=100) if search else h.EMPTY_SCOPE
    catalog = [h.location(h.prose(2, 'v2', h.PLAN['first']))] if search else []
    inner = dict(h.make_task(task, catalog, False), scope=scope)
    tail = dict(tools=12, decisions=left, readUnitsPerQuery=4096, time=60000)
    return h.wire_units(inner, history, tail, False)


@lru_cache(maxsize=1)
def prefix():
    # Before R08's cut the fixture settles 31 decisions in four sessions.
    # A reply has no charge, but it contributes to every later input.
    h = wire_helpers()
    ask = dict(kind='ask', text='请补充。')
    settled = []
    for i in range(MAX_STEPS):
        target, turn = divmod(i, 10)
        if not turn:
            history = []
        left = min(10 - turn, MAX_STEPS - i)
        length = size(target + 1, left, history)
        if i == MAX_STEPS - 1:
            return settled, length + 4 * MAX_OUT
        settled.append([length, h.units(h.encode(ask)), 'settle'])
        history.extend([dict(decision=ask), dict(author='继续。')])


def balance(prior, reserved=0, unknown=0, step=0):
    calls = len(prior) + int(bool(reserved or unknown or step))
    paid = sum(length + 4 * out for length, out, _ in prior) + step
    free = FEE - paid - reserved - unknown
    assert calls <= MAX_STEPS and free >= 0
    return dict(activeMs=5 * len(prior), waitMs=0, paid=paid, reserved=reserved,
                unknownCost=unknown, requests=calls, feeLeft=free)


def summary(events, charges, totals, *, behind=False, generation=0, owner=False, blocked=None):
    phase = {'sent': 'unknown', 'settle': 'waiting'}.get(events[-1], 'ready')
    return dict(cursor=len(events), linked=len(events) - int(behind), generation=generation,
                attempts=events.count('settle'), phase=phase, owner=owner,
                totals=totals, events=events, charges=charges,
                **({'blocked': blocked} if blocked else {}))


def expected(n, sample, fixed):
    no_hold, sent = n in (1, 2), n in (5, 6)
    first = n in (2, 4, 6)
    hook = ('beforeReserve' if no_hold else 'sent' if sent else
            'journal/reserve' if n == 9 else 'reserve')
    cuts = [dict(exit=-9, stage={8: 'last', 9: 'collision'}.get(n, 'search'), hook=hook)]
    if n == 7:
        cuts.append(dict(exit=-9, stage='second', hook='journal/release'))
    entries, charges, settled = ['start'], [], []
    hold = size(1, 10, search=n != 9) + 4 * MAX_OUT
    if n == 8:
        settled, hold = prefix()
        entries.extend(['reserve', 'sent', 'settle', 'reply'])
        charges.append(settled[-1][0] + 4 * MAX_OUT)
    if not no_hold:
        entries.append('reserve')
        charges.append(hold)
    if sent:
        entries.append('sent')
    if n == 7:
        entries.append('release')
    before = balance(settled, hold if entries[-1] == 'reserve' else 0, hold if sent else 0)
    opening = summary(entries, charges, before, behind=n in (7, 9),
                      blocked='unknown' if sent else None)
    row = dict(id=f'R{n:02}', sample=sample, cuts=cuts, recoverFirst=first,
               priorCalls=['ask'] * len(settled), before=opening,
               automatic=0, calls=0, drafts=0, revision=0, target=1,
               steps=2 * len(settled) + int(not no_hold), oldState='running')
    if not no_hold:
        row.update(receiptBefore='pending', receiptAfter='pending')
    if n == 10:
        return dict(row, restore='checkpoint_conflict', change='checkpoint_conflict',
                    damaged=True, rawAfter=entries, holdAfter=hold)
    if n == 8:
        row.update(target=4, settled=settled)
        if not fixed:
            # The full goal was checked before the last unused slot returned.
            return dict(row, change='request_limit', old=opening)
    if n == 9:
        if not fixed:
            # The old control path used an ID already present in the journal.
            return dict(row, collision='correct', targetAfterCollision=2, target=2,
                        oldState='cancelled', receiptBefore='absent', receiptAfter='absent',
                        steps=0, change='draft_conflict', old=dict(opening, blocked='draft_conflict'))
        row.update(collision='request_conflict', targetAfterCollision=1, receiptBefore='claimed')
    if first:
        row.update(priorRestore='unknown' if sent else 'ready')

    released = n == 4 or (fixed and n in (3, 7, 8, 9))
    if released:
        if entries[-1] != 'release':
            entries = [*entries, 'release']
        row.update(receiptAfter='released', replay=dict(
            released=True, owner=False, cursor=len(entries), reserved=0))
    blocked = sent or (n == 3 and not fixed)
    left = MAX_STEPS - len(settled)
    status = 'unknown' if sent else 'draft_conflict'
    row.update(target=row['target'] + 1, change='correct', repeat='correct',
               oldState='cancelled', freshOwner=True, oldReopen=status,
               afterCorrect=before if blocked else balance(settled))
    if not first:
        row['oldRestore'] = status
    fresh, new_charges = ['start'], []
    if blocked:
        end = before
        row.update(step='checkpoint_busy', retry='checkpoint_busy', freshRestore='ready')
    else:
        h = wire_helpers()
        length = size(row['target'], min(10, left))
        assert length + 4 * MAX_OUT <= row['afterCorrect']['feeLeft']
        output = h.units(h.encode(dict(kind='ask', text='请确认新版。')))
        end = balance(settled, step=length + 4 * output)
        fresh.extend(['reserve', 'sent', 'settle'])
        new_charges.append(length + 4 * MAX_OUT)
        row.update(step='waiting', freshRestore='waiting', calls=1, steps=row['steps'] + 1)
        if n == 8:
            assert end['requests'] == MAX_STEPS
            row['overflow'] = 'request_limit'
    row['new'] = summary(fresh, new_charges, end, generation=1, owner=True)
    row['old'] = summary(entries, charges, end, behind=n == 7 and not fixed,
                         generation=int(first and not sent), blocked=status)
    return row


def verify(rows, fixed: bool):
    assert type(fixed) is bool and len(rows) == len(CASES) * 3
    h = wire_helpers()
    for i, row in enumerate(rows):
        sample, index = divmod(i, len(CASES))
        reference = expected(index + 1, sample, fixed)
        for k in sorted(reference):
            assert k in row and h.encode(row[k]) == h.encode(reference[k]), (
                reference['id'], sample, k, 'reserve evidence mismatch')
        assert row.keys() == reference.keys()
    return dict(rows=len(rows), kills=sum(len(r['cuts']) for r in rows),
                releases=sum(r.get('receiptAfter') == 'released' for r in rows),
                unknown=sum(r['before']['phase'] == 'unknown' for r in rows),
                newCalls=sum(r['calls'] for r in rows),
                afterRelease=rows[7].get('afterCorrect', {}).get('requests'),
                finalRequests=rows[7].get('new', {}).get('totals', {}).get('requests'))


def tamper(rows):
    """Synchronize each bad value across all three copies."""
    verify(rows, True)
    changes = [
        (1, 'before.owner', True), (1, 'calls', 2), (2, 'priorRestore', 'unknown'),
        (2, 'old.generation', 2), (3, 'old.events', ['start', 'reserve']),
        (3, 'afterCorrect.reserved', 13737), (3, 'oldState', 'running'),
        (3, 'replay.released', False), (3, 'new.owner', False),
        (4, 'receiptAfter', 'pending'), (4, 'old.generation', 0),
        (5, 'before.phase', 'ready'), (5, 'afterCorrect.unknownCost', 0),
        (5, 'retry', 'waiting'), (5, 'automatic', 1), (6, 'oldReopen', 'ready'),
        (6, 'afterCorrect.feeLeft', FEE), (7, 'cuts.1.exit', 0),
        (7, 'old.linked', 2), (7, 'old.events', ['start', 'reserve', 'release', 'release']),
        (7, 'steps', 3), (7, 'replay.owner', True), (8, 'settled.30.0', 1),
        (8, 'afterCorrect.requests', 32), (8, 'afterCorrect.activeMs', 0),
        (8, 'new.totals.paid', 0), (8, 'overflow', 'correct'),
        (9, 'receiptBefore', 'absent'), (9, 'collision', 'correct'),
        (9, 'targetAfterCollision', 2), (9, 'drafts', 1), (10, 'holdAfter', 0),
        (10, 'rawAfter', ['start', 'reserve', 'release']), (10, 'restore', 'ready'),
        (10, 'change', 'correct'), (10, 'damaged', False), (10, 'revision', 1),
    ]
    for n, path, wrong in changes:
        bad = deepcopy(rows)
        for row in bad[n - 1::len(CASES)]:
            obj = row
            *keys, field = path.split('.')
            for key in keys:
                obj = obj[int(key) if isinstance(obj, list) else key]
            key = int(field) if isinstance(obj, list) else field
            assert obj[key] != wrong
            obj[key] = wrong
        try:
            verify(bad, True)
        except AssertionError:
            continue
        raise AssertionError((n, path, 'bad reserve accepted'))
    return len(changes)
