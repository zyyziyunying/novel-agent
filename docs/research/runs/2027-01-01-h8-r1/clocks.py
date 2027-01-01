"""Reconstruct the C01–C09 times, closed sessions and decisions independently."""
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
CASES = json.loads((HERE / 'cases.json').read_text(encoding='utf-8'))['clocks']
assert list(CASES) == [f'C{i:02}' for i in range(1, 10)]
START = 1000
ACTIVE = 180000
CLAIM = START + ACTIVE - 1
DEADLINE = START + ACTIVE
FEE = 245760


@lru_cache(maxsize=1)
def wire_helpers():
    # H8.3 supplies the pinned prompt, selection, UTF-16 and schema encoding.
    src = HERE.parent / '2026-12-31-h83/verify.py'
    assert hashlib.sha256(src.read_bytes()).hexdigest() == (
        '1eac41defcf1122cc9679041ccf8fe13e154c9f608ecd8a541ecfe4df813de89')
    return SimpleNamespace(**runpy.run_path(str(src)))


def phantom_frame(left):
    """Original host only. An erroneously refunded millisecond allowed an ask."""
    h = wire_helpers()
    session = dict(target=2, permission=1, grants=[], observer=None, instruction='仅核实，缺证追问。')
    task = h.make_task(session, [], False)
    inner = dict(task, scope=h.EMPTY_SCOPE)
    tail = dict(tools=12, decisions=10, readUnitsPerQuery=4096, time=min(left, 60000))
    size = h.wire_units(inner, [], tail, False)
    view = h.digest(dict(inner, history=[], remaining=dict(tail, time=0)))
    return dict(action=1, units=h.wire_units(task, [], tail, False), inner=size, ranges=[],
                visible=[], view=view, at=DEADLINE, until=DEADLINE+tail['time'],
                charge=size+4*2048, originalUnits=0, hydratedUnits=0, run='lead',
                output=h.units(h.encode(dict(kind='ask', text='保留信封状态吗？'))), status='settle')


def totals(elapsed, frame=None):
    paid = frame['inner'] + 4*frame['output'] if frame else 0
    return dict(activeMs=elapsed, waitMs=0, paid=paid, reserved=0, unknownCost=0,
                requests=int(frame is not None), feeLeft=FEE-paid)


def expected(case, sample, fixed):
    at = {
        'C01': CLAIM, 'C02': CLAIM-1, 'C03': START, 'C04': START, 'C05': START,
        'C06': None, 'C07': CLAIM-1, 'C08': None, 'C09': CLAIM-1,
    }[case]
    control = {'C04': 'expired', 'C07': 'revoke', 'C08': 'stop', 'C09': 'disable'}.get(case, 'cancel')
    changed_boot = case == 'C05'
    valid = at is not None and at >= CLAIM and not changed_boot
    audit_used = (CLAIM if fixed else (at if at is not None else START)) - START
    no_cancel = case == 'C04'
    if no_cancel:
        stop = None
    elif at is None or (fixed and not valid):
        stop = -1
    else:
        stop = at
    # -1 denies any further execution. An untrusted close conservatively
    # reserves the remaining execution allowance, never an extra decision.
    closed_at = CLAIM if no_cancel else stop
    spent = ACTIVE if closed_at == -1 else closed_at - START
    if control in ('revoke', 'stop', 'disable'):
        correction = 'draft_conflict'
    elif fixed and closed_at == -1:
        correction = 'expired'
    else:
        correction = 'correct'
    created = correction == 'correct'
    active = spent + int(created)  # one further millisecond since the correction
    frame = phantom_frame(ACTIVE-active) if created and active < ACTIVE else None
    row = dict(id=case, mode=CASES[case], sample=sample, initial=START,
               claimedAt=CLAIM, clockFloor=CLAIM, prior=totals(ACTIVE-1), generation=1,
               sameBoot=not changed_boot, asOf=at, audit=totals(audit_used), owner=False,
               blocked=None if valid else 'expired', control=control,
               closure=dict(state='running' if no_cancel else 'cancelled', stop=stop, floor=CLAIM),
               restoredClock=totals(spent), correction=correction,
               after=totals(active, frame),
               finalClosure=dict(state='cancelled', stop=closed_at, floor=DEADLINE if frame else CLAIM),
               goal=control if control in ('revoke', 'stop') else 'active',
               enabled=control != 'disable', epoch=int(control == 'disable'), newReceipt=created,
               calls=int(frame is not None), automatic=0, revision=0, drafts=0)
    if created:
        row.update(step='waiting' if frame else 'expired', frames=[frame] if frame else [])
    if changed_boot:
        # h has no newer claim. Its time is unchanged, only the boot differs.
        row.update(secondControl='cancel',
                   secondClosure=dict(state='cancelled', floor=START, stop=-1 if fixed else START))
    if control == 'disable':
        # h has a lower floor, so this same moment is valid for h alone.
        row.update(secondClosure=dict(state='cancelled', floor=at if fixed else START, stop=at))
    return row


def verify(rows, fixed: bool):
    assert len(rows) == 27 and type(fixed) is bool
    h = wire_helpers()
    for i, row in enumerate(rows):
        sample, index = divmod(i, 9)
        code = f'C{index + 1:02}'
        reference = expected(code, sample, fixed)
        assert h.encode(row) == h.encode(reference), (code, sample, 'clock evidence mismatch')
    failures = [r['id'] for r in rows if r['calls'] and r['sample'] == 0]
    assert failures == ([] if fixed else ['C02', 'C03', 'C05'])
    return dict(rows=len(rows), overrunCases=failures, calls=sum(r['calls'] for r in rows),
                untrustedStops=sum(r['closure']['stop'] == -1 for r in rows))


def tamper(rows):
    """Reject each mutation even when all three repetitions agree."""
    verify(rows, True)
    changes = [
        ('C01', 'step', 'waiting'), ('C01', 'after.activeMs', ACTIVE-1),
        ('C02', 'generation', 0), ('C02', 'closure.stop', CLAIM-1),
        ('C02', 'newReceipt', True), ('C02', 'clockFloor', CLAIM-1),
        ('C03', 'restoredClock.activeMs', 0), ('C03', 'calls', 1),
        ('C04', 'control', 'correct'), ('C04', 'audit.activeMs', 0),
        ('C05', 'secondClosure.stop', START), ('C05', 'sameBoot', True),
        ('C06', 'owner', True), ('C06', 'correction', 'correct'),
        ('C07', 'goal', 'active'), ('C07', 'closure.state', 'running'),
        ('C08', 'control', 'expired'), ('C08', 'automatic', 1),
        ('C09', 'secondClosure.floor', START), ('C09', 'secondClosure.stop', -1),
        ('C09', 'enabled', True), ('C09', 'revision', 1), ('C09', 'drafts', 1),
    ]
    for code, path, value in changes:
        altered = deepcopy(rows)
        for row in altered:
            if row['id'] == code:
                obj = row
                *parents, key = path.split('.')
                for field in parents:
                    obj = obj[field]
                assert obj[key] != value
                obj[key] = value
        try:
            verify(altered, True)
        except AssertionError:
            continue
        raise AssertionError((code, path, 'accepted tampering'))
    return len(changes)
