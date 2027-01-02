"""H8-R3 B + X03–06. Reconstruct the two commit positions and the expected
result for each request independently of the candidate and its snapshots.
The input widths are controls from the same R2 wires; decisions, output
widths, paid units, owners, receipts and effects are derived below.
"""
from collections import Counter
from copy import deepcopy
import json
from pathlib import Path

if not __debug__:
    raise RuntimeError('Enable assertions when checking archived results')

PLAN = json.loads(Path(__file__).with_name('cases.json').read_bytes())
BUSY, CLOSED, BAD = 'checkpoint_busy', 'draft_conflict', 'checkpoint_conflict'
DENIED = 'request_conflict'
DAMAGED = (45, 46, 47)
DECISIONS = {
    'ask': dict(kind='ask', text='如何写这句？'),
    'wait': dict(kind='wait', text='等作者确认。'),
    'answer': dict(kind='answer', text='请补充证据。', refs=[]),
    'stop': dict(kind='stop', text='不再继续。'),
    'tool': dict(kind='tool', name='search', args=dict(query='陈默')),
    'replace': dict(kind='replace', text='林舟只听说过陈默。', refs=['lead/e1-1']),
    'invalid': dict(kind='noSuchDecision'),
    'report': dict(kind='report', text='保留姓名，只写听说。', refs=[], counterRefs=[], gaps=[]),
    'consume': dict(kind='delegate', name='wait', args=dict(key='read', run='r1')),
    **{key: dict(kind='delegate', name='spawn', args=dict(
        key=key, mode='fresh', question='哪一处动静最易泄露身份？', purpose='决定是否保留节奏',
        deliverable='observation', until=101, stop='找到直接依据或说明缺口', refs=[], preset=None))
       for key in ('first', 'second')},
}
PHASE = dict(ask='waiting', wait='waiting', answer='answered', replace='done',
             invalid='failed', stop='stopped')
# Outer frame billed for the two fixed schedule actions.
WIDTHS = dict(first=(0, 5474), second=(0, 5894), consume=(0, 5894),
              report=(2488, 2423), replace=(3784, 3716))


def canonical(value):
    return json.dumps(value, ensure_ascii=False, separators=(',', ':'), sort_keys=True)


def equal(got, expected, name):
    if canonical(got) != canonical(expected):
        fields = [k for k in set(got) | set(expected)
                  if k not in got or k not in expected or canonical(got[k]) != canonical(expected[k])]
        field = sorted(fields)[0]
        raise AssertionError(f'{name} {field}: observed {got.get(field)!r}, wanted {expected.get(field)!r}')


def scenario(name, n):
    if name.startswith('X'):
        hook = PLAN['afterOnly'][name]
        if hook.startswith('archive/'):
            return 'ask', 'stop', ['journal/settle', hook]
        return 'invalid', 'recover' if n == 51 else 'none', [hook]
    parts = PLAN['history'][name].split('/')
    op = parts[-1]
    if n <= 12:
        return 'ask', op, ['settle' if parts[1] == 'linked' else 'journal/settle']
    if n == 13:
        return 'invalid', 'none', []
    if n <= 18:
        return 'invalid', op, ['invalid' if 'linked' in parts else 'journal/invalid']
    if n <= 32:
        return parts[0], op, ['journal/settle']
    if n <= 40:
        hook = {'journal/report': ['journal/settle'], 'report': ['settle'],
                'journal/received': ['journal/received'],
                'recovery/received': ['journal/settle', 'journal/received']}
        return 'report', op, hook['/'.join(parts[:-1])]
    if n <= 42:
        return 'report', 'stop' if op == 'cancelSibling' else op, ['settle']
    if n <= 44:
        return 'release', op, ['reserve', 'journal/release']
    return 'ask', 'revoke', ['journal/settle']


def journal(n, action):
    """Construct the legal journal prefix at the last interruption."""
    events = [['start', 'lead']]
    billed = []

    def enter(decision):
        run = 'r1' if decision == 'report' else 'lead'
        inner, outer = WIDTHS.get(decision, (3188, 3120))
        cost = inner or outer
        events.append(['reserve', run, inner, outer, cost + 4 * 2048])
        if decision == 'release':
            events.append(['release', run])
            return
        events.append(['sent', run])
        data = DECISIONS[decision]
        units = len(canonical(data).encode('utf-16-le')) // 2
        if decision == 'invalid':
            events.append(['invalid', run, None, units])
        else:
            events.append(['settle', run, data['kind'], units])
        billed.append(cost + 4 * units)

    if action == 'replace':
        enter('tool')
    if action in ('consume', 'report'):
        enter('first')
    if n == 41:
        enter('second')
    if action == 'consume':
        enter('report')
        events.append(['received', 'r1'])
    enter('first' if action == 'spawn' else action)
    if 37 <= n <= 40:
        events.append(['received', 'r1'])
    if n == 41:
        events.append(['cancelChild', 'r2'])
    return events, billed


def expected(name, sample, fixed):
    n = int(name[1:]) + (46 if name.startswith('X') else 0)
    action, op, hooks = scenario(name, n)
    before, fees = journal(n, action)
    events = list(before)
    claim = op == 'recover'
    owner = claim and (not fixed or action != 'invalid')
    if claim and action == 'report' and events[-1][0] != 'received':
        events.append(['received', 'r1'])
    phase = PHASE.get(action, 'ready')
    # report is intentionally unresolved between settle and received.
    known = n not in DAMAGED
    linked_ask = 7 <= n <= 12
    linked_failure = n in (13, 17, 18, 52)
    prepublished = linked_ask or (fixed and linked_failure)
    normal = linked_ask or (claim and action != 'invalid')
    resolved = normal or (fixed and known)
    draft = action == 'replace' and claim
    generation = int(n != 13)
    prefix = len(before) - 1
    if linked_ask or linked_failure or n in (35, 36, 41, 42):
        prefix = len(before)
    if n in (39, 40):  # both settle and received are ahead
        prefix -= 1
    if n == 47:
        prefix += 2
    control = dict(state='active', target=1, permission=1, round=1, control=1)
    state = 'waiting' if linked_ask else 'failed' if linked_failure else 'running'
    start = dict(state=state, dialog=int(linked_ask), goal=control, enabled=1,
                 cursor=len(before), linked=prefix, generation=generation,
                 prefix=n != 47, head=n != 45, fp=n != 46, reservedBy=True,
                 recorded=prepublished, events=before, books=0, control=False)
    final = deepcopy(start)
    final.update(events=events, cursor=len(events), generation=generation + owner,
                 recorded=resolved, control=op != 'none', books=int(draft))
    if claim or resolved:
        final['linked'] = len(events)
    if claim:
        final['state'] = 'running' if phase == 'ready' else phase
        final['dialog'] = int(phase == 'waiting')
    elif op not in ('none', 'reselect') and n != 17:
        final['state'] = 'cancelled'
    if op in ('reselect', 'stop', 'revoke', 'correct'):
        final['goal']['control'] += 1
        if op in ('stop', 'revoke'):
            final['goal']['state'] = op
        if op != 'stop':
            field = dict(reselect='round', revoke='permission', correct='target')[op]
            final['goal'][field] += 1
    final['enabled'] = int(op != 'disable')

    if resolved:
        # A sibling cancellation after the report does not own its receipt.
        pos = len(events) - int(n == 41)
        receipt = dict(request='step-history', phase=phase, cursor=pos,
                       token=normal, released=action == 'release')
        if normal:
            receipt['attempts'] = len(fees)
        else:
            receipt.update(kind=events[pos-1][0], historical=True)
    else:
        receipt = dict(blocked=DENIED if n == 46 else BUSY)
    paid = sum(fees)
    jobs = {}
    if action == 'spawn':
        jobs['r1'] = 'ready'
    if action == 'consume':
        jobs['r1'] = 'consumed'
    if action == 'report':
        jobs['r1'] = 'received' if ['received', 'r1'] in events else 'reported'
    if n == 41:
        jobs['r2'] = 'cancelled'
    observed = {} if n in (45, 47, 48) else dict(
        owner=owner, jobs=jobs, consumed=['r1'] if action == 'consume' else [],
        totals=dict(activeMs=0, waitMs=0, paid=paid, reserved=0, unknownCost=0,
                    requests=len(fees), feeLeft=PLAN['limits']['fee'] - paid),
        phase=phase, attempts=len(fees), refs=['lead/e1-1'] if action in ('tool', 'replace') else [])
    denied = {k: DENIED for k in ('reuse', 'other', 'restore', 'control', 'write')}
    blocked = BAD if n in (45, 47) else 'expired' if n == 48 else CLOSED
    denied.update(oldStep=BUSY if claim and phase in ('ready', 'waiting') else blocked,
                  oldRestore=BAD if blocked == BAD else BUSY)
    if not claim:
        denied.update(atCut=blocked, restoreAtCut=blocked)
    row = dict(
        id=name, sample=sample, action=action, op=op, cuts=[dict(hook=h, exit=-9) for h in hooks],
        before=start, after=final, outcome=None if op == 'none' else op, phase=phase if claim else None,
        granted=owner, controlStable=True, observed=observed, first=receipt, replay=receipt,
        changed=resolved and not prepublished, stable=True, unchanged=True, denied=denied,
        automatic=0, dispatches=dict(spawn=0, release=0, replace=2).get(action, 1),
        revision=0, proposals=0, sameHeads=True, sameCoverage=True)
    if n == 13:
        row['error'] = '未知决定'
    if draft:
        row['draft'] = dict(valid=True, fragment=DECISIONS['replace']['text'], chapter=2)
    if n == 48:
        row['sibling'] = 'cancelled'
    if len(hooks) == 2:
        first_cut = deepcopy(start)
        # X03/04 must roll back the entire work transaction. B39–40/43–44
        # append precisely one more event on the interrupted recovery.
        if n <= 48:
            first_cut['events'].pop()
            first_cut['cursor'] -= 1
        row['interrupted'] = first_cut
    return row


def check(row, fixed):
    equal(row, expected(row['id'], row['sample'], fixed), row['id'])


def verify(rows, fixed):
    ids = list(PLAN['history']) + (['X03', 'X04', 'X05', 'X06'] if fixed else [])
    assert Counter((r['id'], r['sample']) for r in rows) == Counter(
        (key, i) for key in ids for i in range(PLAN['rounds']))
    for r in rows:
        check(r, fixed)
    ambiguous = sum(r['id'] in ('B45', 'B46', 'B47') for r in rows)
    unresolved = sum(not r['after']['recorded'] for r in rows) - ambiguous
    return dict(rows=len(rows), kills=sum(len(r['cuts']) for r in rows), unresolved=unresolved,
                historical=sum(r['replay'].get('historical', False) for r in rows),
                published=sum(r['replay'].get('token', False) for r in rows), ambiguous=ambiguous)


def negative(rows):
    """A one-field corruption of each order must fail even in isolation."""
    verify(rows, True)
    changes = [
        ('B01', 'after.generation', 1), ('B02', 'first.historical', False),
        ('B03', 'replay.token', True), ('B04', 'after.linked', 3),
        ('B05', 'denied.restoreAtCut', 'ready'), ('B06', 'after.enabled', 1),
        ('B07', 'replay.token', False), ('B08', 'changed', True),
        ('B09', 'stable', False), ('B10', 'after.goal.target', 1),
        ('B11', 'controlStable', False), ('B12', 'denied.write', 'ok'),
        ('B13', 'error', 'expired'), ('B14', 'observed.owner', True),
        ('B15', 'first.kind', 'settle'), ('B16', 'observed.totals.paid', 0),
        ('B17', 'before.recorded', False), ('B18', 'denied.control', 'start'),
        ('B19', 'observed.refs', []), ('B20', 'dispatches', 2),
        ('B21', 'observed.jobs.r1', 'cancelled'), ('B22', 'after.events.1.4', 8192),
        ('B23', 'observed.consumed', []), ('B24', 'observed.consumed', ['r1', 'r1']),
        ('B25', 'phase', 'ready'), ('B26', 'after.state', 'waiting'),
        ('B27', 'observed.phase', 'done'), ('B28', 'first.request', 'control'),
        ('B29', 'draft.chapter', 3), ('B30', 'after.books', 1),
        ('B31', 'automatic', 1), ('B32', 'denied.atCut', 'ready'),
        ('B33', 'observed.jobs.r1', 'reported'), ('B34', 'replay.kind', 'received'),
        ('B35', 'before.linked', 6), ('B36', 'after.recorded', False),
        ('B37', 'after.cursor', 9), ('B38', 'observed.jobs.r1', 'consumed'),
        ('B39', 'interrupted.cursor', 8), ('B40', 'before.linked', 7),
        ('B41', 'replay.cursor', 11), ('B42', 'after.goal.round', 1),
        ('B43', 'first.released', False), ('B44', 'observed.totals.feeLeft', 245761),
        ('B45', 'after.head', True), ('B46', 'replay.blocked', BUSY),
        ('B47', 'after.prefix', True), ('B48', 'sibling', 'running'),
        ('X03', 'before.linked', 4), ('X04', 'before.recorded', True),
        ('X05', 'cuts.0.exit', 0), ('X06', 'cuts.0.hook', 'invalid/receipt'),
    ]
    assert {c[0] for c in changes} == {r['id'] for r in rows}
    for ident, path, value in changes:
        row = deepcopy(next(r for r in rows if r['id'] == ident))
        parts = [int(k) if k.isdigit() else k for k in path.split('.')]
        target = row
        for key in parts[:-1]:
            target = target[key]
        assert target[parts[-1]] != value
        target[parts[-1]] = value
        try:
            check(row, True)
        except AssertionError:
            continue
        raise AssertionError((ident, path, 'mutation accepted'))
    return len(changes)
