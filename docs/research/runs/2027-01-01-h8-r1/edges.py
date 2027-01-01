"""Extra reader-reserve cuts, excluded from the 99-case acceptance count."""
from functools import lru_cache
import hashlib
import json
from pathlib import Path
import runpy
from types import SimpleNamespace


if not __debug__:
    raise RuntimeError('Assertions must be enabled')


@lru_cache(maxsize=1)
def reader_charge():
    # The first action scheduled a blind reader. Its own view has no history,
    # tools or grants. The remaining budget reflects that scheduling action.
    path = Path(__file__).resolve().parents[1] / '2026-12-31-h83/verify.py'
    assert hashlib.sha256(path.read_bytes()).hexdigest() == (
        '1eac41defcf1122cc9679041ccf8fe13e154c9f608ecd8a541ecfe4df813de89')
    h = SimpleNamespace(**runpy.run_path(str(path)))
    task = dict(h.make_task(dict(target=1, permission=1), [], True), scope=h.EMPTY_SCOPE)
    tail = dict(decisions=9, tools=11, readUnitsPerQuery=4096, time=60000)
    return h.wire_units(task, [], tail, True) + 4 * 2048


def expected(n, fixed):
    op = {1: 'retry', 2: 'add'}.get(n, 'cancelChild')
    hook = {3: 'event/reserve', 4: 'journal/reserve'}.get(n, 'reserve')
    cancelled = op == 'cancelChild'
    restore = n == 4 or (fixed and n != 3)
    blocked = not fixed and n in (1, 2, 5)
    events = ['start', 'reserve', 'sent', 'settle']
    if n != 3:
        events.append('reserve')
    before = dict(events=events, linked=len(events) - int(n == 4), generation=1,
                  owner=False, child='ready', reserved=reader_charge() if n != 3 else 0,
                  requests=1 + int(n != 3), state='running', recorded=False)
    row = dict(id=f'E0{n}', op=op, cut=dict(hook=hook, exit=-9), before=before,
               automatic=0, revision=0, target=1 + int(cancelled))
    if restore:
        row.update(attempt='draft_conflict' if n == 4 else 'checkpoint_busy',
                   after=before, restore='ready', retry=op)
        events = [*events, 'release']
    if cancelled:
        row['correct'] = 'correct'
        events = [*events, 'cancelChild']
    state = 'superseded' if n == 1 else 'running'
    applied = dict(before, events=events, linked=len(events), generation=1 + int(restore),
                   child='cancelled' if cancelled else 'ready', state=state, recorded=True,
                   reserved=reader_charge() if blocked else 0, requests=1 + int(blocked))
    if not restore:
        row.update(attempt=op, after=applied)
    row['final'] = dict(applied, state='cancelled' if cancelled else state, requests=2)
    if blocked:
        return dict(row, calls=[], step='checkpoint_busy', replay='checkpoint_busy')
    replay = 'released' if restore else 'notExecuted' if fixed else 'draft_conflict'
    call = dict(session='fix' if cancelled else 'branch', run='lead')
    return dict(row, calls=[call], step='waiting', replay=replay)


def verify(rows, fixed: bool):
    assert type(fixed) is bool and len(rows) == 5
    for n, row in enumerate(rows, 1):
        assert json.dumps(row, sort_keys=True, allow_nan=False) == json.dumps(
            expected(n, fixed), sort_keys=True), (n, 'reader reserve edge mismatch')
    return dict(rows=len(rows), kills=sum(r['cut']['exit'] == -9 for r in rows),
                releases=sum(r['replay'] == 'released' for r in rows),
                held=sum(r['final']['reserved'] > 0 for r in rows),
                calls=sum(len(r['calls']) for r in rows))
