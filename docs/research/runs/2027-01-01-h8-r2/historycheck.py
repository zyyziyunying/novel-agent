"""Independent R2 terminal-control and reply evidence reducer. No database access."""
from copy import deepcopy
import hashlib
import json
from pathlib import Path

if not __debug__:
    raise RuntimeError('Verification requires enabled assertions')

HERE = Path(__file__).resolve().parent
PLAN = json.loads((HERE / 'cases.json').read_bytes())
SHARED = list(PLAN['history'])
assert SHARED == [f'H{i:02}' for i in range(1, 15)]
assert PLAN['afterOnly']['X04'] == 'terminal/commit' and PLAN['rounds'] == 3
CONFLICT = 'request_conflict'
CLOSED = 'draft_conflict'
BUSY = 'checkpoint_busy'


def reference():
    # Use the frozen H8.4 search/ask trajectory preceding the identical
    # author reply. No author command or replay may add a billable step.
    raw = (HERE.parent / '2026-12-31-h84/results.jsonl').read_bytes()
    assert hashlib.sha256(raw).hexdigest() == 'b2455a583e8dc9368c7e67ac84b3e1cb68161d5c21638217a20ae156729f87aa'
    case = next(row for row in map(json.loads, raw.splitlines()) if row['case'] == 'wait30s')
    lead = case['sessions'][0]
    initial = lead['events'][:8]
    assert [e['kind'] for e in initial] == ['start'] + ['reserve', 'sent', 'settle'] * 2 + ['reply']
    text = initial[-1]['data']['author']
    assert text == '别写成亲见，明确说是听说。'
    return text, [entry['inner'] + 4 * entry['output'] for entry in lead['frames'][:2]]


TEXT, PAID = reference()


def expected(case, sample, fixed):
    op, point = PLAN['history'][case].split('/') if case in SHARED[:9] else ('revoke', 'journal')
    linked = point == 'linked'
    committed = point != 'event'
    # A wrong command fingerprint cannot serve as a proof of identity.
    # A failed clock or *another* damaged log seals the goal, but the
    # matching reply in the healthy log remains valid historical evidence.
    trusted = case not in ('H10', 'H11')
    seal = case in ('H10', 'H12', 'H13')
    completed = linked or (trusted and (fixed or op == 'correct'))
    hook = dict(event='event/reply', journal='journal/reply', linked='reply')[point]
    cuts = [dict(hook=hook, exit=-9)]
    if case in ('H14', 'X04'):
        cuts.append(dict(hook='committed' if case == 'H14' else 'terminal/commit', exit=-9))

    def snapshot(retired):
        recorded = linked or (retired and completed)
        visible = recorded and committed
        result = dict(
            goal=op if retired and op != 'correct' else 'active',
            target=1 + int(retired and op == 'correct'),
            permission=1 + int(retired and op == 'revoke'),
            control=1 + int(retired),
            session='cancelled' if retired else ('running' if linked else 'waiting'),
            generation=1, cursor=7 + int(committed), linked=7 + int(visible),
            prefix=True, headBroken=case == 'H10', wrongId=case == 'H11',
            logged=[TEXT] if committed else [], dialog=[TEXT] if visible else [],
            stop=(-1 if seal else 1000) if retired else None,
            pending=not recorded, paid=PAID, recorded=retired,
        )
        if case == 'H13':
            result['sibling'] = 'cancelled' if retired else 'running'
        return result

    control = dict(work='ferry', root='g', request='retire', op=op)
    if op == 'correct':
        control['session'] = 'retire'
    if not completed:
        reply = dict(blocked=CONFLICT if case == 'H11' else BUSY)
    elif not committed:
        reply = dict(request='answer', phase='waiting', released=False, notExecuted=True)
    elif not linked:
        reply = dict(request='answer', phase='ready', cursor=8, released=False, historical=True)
    else:
        reply = dict(request='answer', phase='ready', cursor=8, released=False, attempts=2,
                     originalToken=True)

    # The replay token issued before event 8 becomes stale if it committed.
    # The token for the exact current position must be rejected as well.
    reason = 'checkpoint_conflict' if case == 'H10' else 'expired' if seal else CLOSED
    denied = dict(restore=reason, step=reason)
    checks = dict(issued=dict(restore=BUSY if committed and case != 'H10' else reason, step=reason),
                  current=denied, otherText=CONFLICT, otherSession=CONFLICT,
                  otherControl=CONFLICT, otherWrite=CONFLICT)
    if linked:
        checks['receipt'] = denied
    if op != 'correct':
        checks['correction'] = CLOSED
    row = dict(id=case, sample=sample, cuts=cuts, before=snapshot(False),
               control=control, controlStable=True, retired=snapshot(True),
               received=reply, replay=reply, changed=completed and not linked,
               stable=True, blocked=checks, final=snapshot(True), automatic=0,
               calls=[dict(session='g', run='lead')] * 2, revision=0, proposals=0,
               sameHeads=True, sameCoverage=True, drafts=0)
    if case == 'H13':
        row['siblingBroken'] = True
    if case in ('H14', 'X04'):
        # H14 loses the acknowledgment. X04 rolls back the work transaction.
        row['interrupted'] = snapshot(case == 'H14')
    return row


def encode(value):
    return json.dumps(value, sort_keys=True, ensure_ascii=False, allow_nan=False)


def verify(rows, fixed: bool):
    assert type(fixed) is bool
    cases = SHARED + (['X04'] if fixed else [])
    assert len(rows) == len(cases) * PLAN['rounds']
    for index, row in enumerate(rows):
        sample, slot = divmod(index, len(cases))
        want = expected(cases[slot], sample, fixed)
        assert encode(row) == encode(want), (cases[slot], sample,
            [key for key in set(row) | set(want)
             if key not in row or key not in want or encode(row[key]) != encode(want[key])])
    return dict(rows=len(rows), kills=sum(len(row['cuts']) for row in rows),
                historical=sum('historical' in row['replay'] for row in rows),
                notExecuted=sum('notExecuted' in row['replay'] for row in rows),
                unresolvedTrusted=sum(row['final']['pending'] and row['id'] not in ('H10', 'H11')
                                      for row in rows),
                automatic=sum(row['automatic'] for row in rows))


def tamper(rows):
    """Mutate all three samples alike, including replies and ownership checks."""
    verify(rows, True)
    changes = [
        ('H01', 'received.notExecuted', False), ('H01', 'retired.dialog', [TEXT]),
        ('H02', 'received.historical', False), ('H02', 'blocked.current.restore', 'ready'),
        ('H03', 'replay.originalToken', False), ('H03', 'blocked.receipt.step', 'waiting'),
        ('H04', 'final.linked', 8), ('H04', 'retired.pending', True),
        ('H05', 'replay', dict(blocked=BUSY)), ('H05', 'final.dialog', [TEXT, TEXT]),
        ('H05', 'received', dict(request='answer', phase='ready', historical=True,
                                 cursor=8, released=False, token='unexpected')),
        ('H06', 'changed', True), ('H06', 'blocked.receipt.restore', 'ready'),
        ('H07', 'control.op', 'stop'), ('H07', 'final.permission', 1),
        ('H07', 'final.paid', [3400]), ('H08', 'received.released', True),
        ('H08', 'automatic', 1), ('H08', 'blocked.correction', 'correct'),
        ('H08', 'blocked.otherWrite', 'ok'), ('H08', 'blocked.otherText', 'ready'),
        ('H09', 'stable', False), ('H09', 'final.generation', 2),
        ('H10', 'final.headBroken', False), ('H10', 'final.pending', False),
        ('H11', 'received', dict(notExecuted=True)), ('H11', 'blocked.otherControl', 'start'),
        ('H12', 'retired.stop', 999), ('H12', 'final.dialog', []),
        ('H13', 'siblingBroken', False), ('H13', 'retired.sibling', 'running'),
        ('H13', 'retired.linked', 7), ('H13', 'final.session', 'running'),
        ('H14', 'interrupted.recorded', False), ('H14', 'controlStable', False),
        ('H14', 'cuts', [dict(hook='journal/reply', exit=-9)]),
        ('X04', 'interrupted.pending', False), ('X04', 'interrupted.goal', 'revoke'),
        ('X04', 'final.recorded', False), ('X04', 'sameCoverage', False),
        ('X04', 'sameHeads', False), ('X04', 'revision', 1),
    ]
    for case, path, replacement in changes:
        altered = deepcopy(rows)
        fields = path.split('.')
        count = 0
        for row in altered:
            if row['id'] != case:
                continue
            target = row
            for field in fields[:-1]:
                target = target[field]
            assert target[fields[-1]] != replacement
            target[fields[-1]] = replacement
            count += 1
        assert count == PLAN['rounds']
        try:
            verify(altered, True)
        except AssertionError:
            continue
        raise AssertionError((case, path))
    return len(changes)
