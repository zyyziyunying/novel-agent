"""Independently verify the reply, branch and request-ID outcomes for H8-R1."""
from copy import deepcopy
import hashlib
import json
from pathlib import Path

if not __debug__:
    raise RuntimeError('Assertions must be enabled')

HERE = Path(__file__).resolve().parent
PLAN = json.loads((HERE / 'cases.json').read_text(encoding='utf-8'))
CASES = list(PLAN['answers'])
assert CASES == [f'A{i:02}' for i in range(1, 15)] and PLAN['samples'] == 3


def reference():
    # The actor performs the same two steps as the frozen R02 lead. The
    # answer, recovery and receipt replays are not billable decisions.
    path = HERE.parent / '2026-12-31-h84/results.jsonl'
    raw = path.read_bytes()
    assert hashlib.sha256(raw).hexdigest() == 'b2455a583e8dc9368c7e67ac84b3e1cb68161d5c21638217a20ae156729f87aa'
    row = next(r for r in map(json.loads, raw.splitlines()) if r['case'] == 'wait30s')
    first, *_ = row['sessions']
    assert [e['kind'] for e in first['events'][:8]] == [
        'start', 'reserve', 'sent', 'settle', 'reserve', 'sent', 'settle', 'reply']
    answer = first['events'][7]['data']['author']
    assert answer == '别写成亲见，明确说是听说。'
    paid = sum(f['inner'] + 4 * f['output'] for f in first['frames'][:2])
    return first['instruction'], first['grants'], answer, paid


INSTRUCTION, GRANTS, ANSWER, PAID = reference()
BUSY = 'checkpoint_busy'
CONFLICT = 'request_conflict'


def status(number, fixed, final):
    # No code path creates a second answer event. In A10 the worker's event
    # rolled back and the parent must explicitly provide a fresh answer.
    committed = final or number != 10
    linked_on_open = number in (3, 6, 9)
    stale = not fixed and number in (1, 4)
    linked = linked_on_open or (final and not stale)
    claimed = final and not stale and number not in (3, 6)
    events = ['start'] + ['reserve', 'sent', 'settle'] * 2
    if committed:
        events.append('reply')
    state = 'running' if linked else 'waiting'
    if final and number in (4, 5, 6, 12):
        state = 'superseded'
    return dict(phase='ready' if committed else 'waiting', cursor=len(events),
                linked=7 + int(linked), generation=1 + int(claimed), owner=False,
                attempts=2, events=events, answers=[ANSWER] if committed else [],
                dialog=[ANSWER] if linked else [], state=state,
                stepIds=int(fixed or (linked and number != 10)),
                controlIds=int(final and not fixed and number == 7),
                businessIds=int(final and not fixed and number == 14),
                paid=PAID, unknown=0)


def branch(number, fixed):
    operation = 'retry' if number in (4, 5, 6, 12) else 'add'
    direct = number in (1, 4)
    blocked = direct and fixed
    text = INSTRUCTION
    if fixed or not direct:
        text += '\n回答：' + ANSWER
    if operation == 'add':
        text += '\n补充：句子短一些。'
    state = 'waiting' if direct else 'running'
    if operation == 'retry' and not blocked:
        state = 'superseded'
    result = dict(initial=BUSY if blocked else operation, stateAfterAttempt=state,
                  created=int(not blocked), control=int(not blocked), parent='g', grants=GRANTS,
                  instruction=text, goal=text, occurrences=int(fixed or not direct),
                  history=0, step='waiting', attempts=1)
    if blocked:
        result.update(recovered='ready', reattempt=operation)
    return result


def expected(number, fixed, sample):
    hook = ('reply' if number in (3, 6, 9) else
            'event/reply' if number == 10 else 'journal/reply')
    cuts = [dict(hook=hook, exit=-9)]
    if number == 11:
        cuts.append(dict(hook='link', exit=-9))
    registered = int(not fixed and number == 14)
    calls = ['g', 'g']
    row = dict(id=f'A{number:02}', sample=sample, cuts=cuts, automatic=0,
               before=status(number, fixed, False), final=status(number, fixed, True),
               calls=calls, sameHeads=True, sameCoverage=True, proposals=registered,
               revision=registered, goals=1 + int(number == 14 or (number == 7 and not fixed)))
    if number == 13:
        row.update(latest='alternate', otherAnswer=['只写当时的信封。'])
        calls.append('alternate')
    if number <= 6 or number in (12, 13):
        row['branch'] = branch(number, fixed)
        calls.append('again')
    if number in (2, 5) or number >= 7:
        row['restore'] = 'waiting' if number == 10 else 'ready'
    if number >= 7:
        row['replay'] = dict(request='answer', phase='ready', cursor=8, attempts=2,
                             released=False, hasToken=True)
        if not fixed and number in (7, 14):
            row['replay'] = dict(blocked=CONFLICT)
    if 7 <= number <= 9:
        row['reuse'] = 'start' if not fixed and number == 7 else CONFLICT
    if number == 10:
        row['fresh'] = 'ready'
        row['replay'] = (dict(request='answer', phase='waiting', notExecuted=True,
                              released=False, hasToken=False) if fixed else dict(blocked=BUSY))
    if number in (10, 11):
        row.update(pending=dict(blocked=BUSY), resolved=row['replay'])
    if number == 11:
        row['interruptedReceipt'] = False
    if number == 12:
        row['retired'] = 'draft_conflict'
    if number == 14:
        calls.extend(['other', 'other'])
        row['conflicts'] = dict(different=CONFLICT if fixed else BUSY,
                                other=CONFLICT if fixed else 'draft_conflict',
                                register=CONFLICT if fixed else 'ok', restore=CONFLICT,
                                start=CONFLICT, save=CONFLICT, registrations=registered)
    return row


def encode(value):
    return json.dumps(value, sort_keys=True, ensure_ascii=False, allow_nan=False, separators=(',', ':'))


def verify(rows, fixed):
    assert type(fixed) is bool and len(rows) == len(CASES) * PLAN['samples']
    for i, row in enumerate(rows):
        sample, offset = divmod(i, len(CASES))
        want = expected(offset + 1, fixed, sample)
        assert encode(row) == encode(want), (want['id'], sample,
            [k for k in set(want) | set(row) if k not in row or k not in want
             or encode(want[k]) != encode(row[k])])
    return dict(records=len(rows), kills=sum(len(r['cuts']) for r in rows),
                lostAnswers=sum(r['branch']['occurrences'] == 0 for r in rows if 'branch' in r),
                doubleOwners=sum(sum(r['final'][k] for k in ('stepIds', 'businessIds', 'controlIds')) > 1
                                 for r in rows),
                proposals=sum(r['proposals'] for r in rows), automatic=sum(r['automatic'] for r in rows))


def tamper(rows):
    """Change all three replicas together. Reject on semantics, not just drift."""
    verify(rows, True)
    patches = [
        (1, ('branch', 'instruction'), INSTRUCTION),
        (1, ('branch', 'goal'), INSTRUCTION),
        (1, ('branch', 'created'), 1),
        (1, ('branch', 'initial'), 'add'),
        (2, ('before', 'owner'), True),
        (3, ('before', 'linked'), 7),
        (4, ('branch', 'stateAfterAttempt'), 'superseded'),
        (4, ('branch', 'control'), 1),
        (4, ('branch', 'recovered'), 'waiting'),
        (5, ('branch', 'grants'), ['read', 'edit', 'share']),
        (6, ('branch', 'occurrences'), 2),
        (7, ('reuse',), 'start'),
        (7, ('final', 'controlIds'), 1),
        (7, ('before', 'stepIds'), 0),
        (8, ('replay', 'attempts'), 3),
        (9, ('cuts', 0, 'exit'), 0),
        (10, ('resolved', 'notExecuted'), False),
        (10, ('replay', 'hasToken'), True),
        (10, ('before', 'answers'), [ANSWER]),
        (11, ('cuts', 1, 'hook'), 'reply'),
        (11, ('interruptedReceipt',), True),
        (11, ('final', 'generation'), 3),
        (12, ('retired',), 'ready'),
        (12, ('final', 'owner'), True),
        (12, ('final', 'dialog'), [ANSWER, ANSWER]),
        (13, ('branch', 'parent'), 'alternate'),
        (13, ('branch', 'goal'), INSTRUCTION + '\n回答：只写当时的信封。'),
        (13, ('final', 'paid'), PAID + 1),
        (14, ('final', 'businessIds'), 1),
        (14, ('revision',), 1),
        (14, ('automatic',), 1),
        (14, ('sameHeads',), False),
        (14, ('sameCoverage',), False),
    ]
    patches.extend((14, ('conflicts', field), 'ok') for field in
                   ('register', 'restore', 'start', 'save', 'other', 'different'))
    for number, keys, value in patches:
        altered = list(rows)
        for i in range(number - 1, len(rows), len(CASES)):
            target = altered[i] = deepcopy(rows[i])
            for key in keys[:-1]:
                target = target[key]
            assert encode(target[keys[-1]]) != encode(value)
            target[keys[-1]] = value
        try:
            verify(altered, True)
        except AssertionError:
            continue
        raise AssertionError((number, keys, 'accepted'))
    return len(patches)
