"""Separate checks for publication and boot changes on two R3 builds.

No reads from serialized results are used as expected values. P01, P02
use the input of C13 and C27. P03 reuses the committed B35 report prefix.
"""
from copy import deepcopy
from pathlib import Path
import runpy
from types import SimpleNamespace

if not __debug__:
    raise RuntimeError('Enable assertions')

HERE = Path(__file__).resolve().parent
T = SimpleNamespace(**runpy.run_path(str(HERE / 'timecheck.py')))
H = SimpleNamespace(**runpy.run_path(str(HERE / 'historycheck.py')))
START, END, DEADLINE = T.START, T.END, T.START + T.CAP // 2


def expected(n, fixed):
    trigger = ('journal/settle', 'journal/settle', 'recover',
               'result/check', 'reselect', 'return')[n - 1]
    key = f'P{n:02}'
    ask = T.wire().units(T.encode(T.ASK))
    at = {1: END - 1000, 2: DEADLINE - 1}.get(n, START)
    row = dict(id=key, cuts=[], trigger=trigger, stages=[], switched=n in (4, 5),
               calls=[] if n in (3, 5) else [at], outcome=dict(error='expired'),
               phase='ready', owner=False, blocked=None, generation=int(n != 5),
               jobs={}, events=[['start', at if n == 1 else START]], attempts=[],
               control=1, round=1, stops=[], stored=False, automatic=0,
               revision=0, drafts=0)
    events = row['events']

    def issued(phase, kind):
        row['replay'] = dict(phase=phase, request='probe', historical=True, kind=kind,
                             cursor=len(events), released=False, token=False)

    if n in (1, 2):
        # Effective time after settle: the author wait is paused, while
        # the active sibling in P02 keeps spending the shared budget.
        events.extend([[k, at] for k in ('reserve', 'sent', 'settle')])
        cutoff = END if n == 1 else DEADLINE + 1
        times = [cutoff - 1, cutoff]
        if fixed:
            times.append(cutoff)  # Historical reconciliation
        active = 0 if n == 1 else (at - START) + (cutoff - START)
        wait = cutoff - at + ((cutoff - START) if n == 1 else 0)
        # Both variants retain the paid event. The earlier candidate
        # published a normal receipt at the exclusive limit.
        c = T.expected('C13' if n == 1 else 'C27', 0, True)
        inner = c['reserve']['inner']
        paid = c['before']['paid'] + inner + 4 * ask
        row.update(reads=times, phase='waiting', blocked='expired',
                   attempts=[[inner, 3130 if n == 1 else 3116, ask]],
                   totals=T.ledger(active, wait, paid, 2 if n == 1 else 1))
        if fixed:
            row['stages'] = ['publish/check']
            issued('waiting', 'settle')
        else:
            row['outcome'] = row['replay'] = dict(
                phase='waiting', request='probe', cursor=4, released=False, token=True)
    elif n == 3:
        prefix, costs = H.journal(35, 'report')
        events.extend([[e[0], START] for e in prefix[1:]])
        if not fixed:
            events.append(['received', DEADLINE])
        times = [DEADLINE - 1] * 2 + [DEADLINE] * (2 if fixed else 3)
        row.update(reads=times, cuts=[dict(hook='settle', exit=-9)],
                   stages=['received/check' if fixed else 'journal/received'],
                   jobs={'r1': 'reported' if fixed else 'received'},
                   blocked='expired', totals=T.ledger(2 * (DEADLINE - START), 0, sum(costs), 2),
                   attempts=[[a[2], a[3], b[3]] for a, b in zip(prefix[1::3], prefix[3::3])])
        issued('ready', 'settle' if fixed else 'received')
    elif n == 5:
        row.update(reads=[START], totals=T.ledger(0, 0, 0, 0))
        if not fixed:
            row.update(round=2, control=2, stops=[START], stored=True,
                       blocked='draft_conflict',
                       outcome=dict(op='reselect', request='probe', token=False))
    else:
        reserve = T.reservation(START, T.CALL)
        events.extend([['reserve', START], ['sent', START]])
        row.update(phase='unknown', blocked='unknown', replay=dict(error='checkpoint_busy'),
                   totals=T.ledger(0, 0, 0, 1, reserve['charge']))
        if n == 4:
            row['reads'] = [START] if fixed else [START, START]
            if not fixed:
                events.append(['settle', START])
                row.update(phase='waiting', blocked=None, attempts=[[reserve['inner'], 3120, ask]],
                           totals=T.ledger(0, 0, reserve['inner'] + 4 * ask, 1))
        else:
            row['reads'] = [None, START, START] if fixed else [None, START]
            if not fixed:
                events.append(['late', START])

    row.update(cursor=len(events), linked=3 if n in (4, 6) else len(events))
    return row


def verify(rows, fixed):
    assert type(fixed) is bool and len(rows) == 6
    for n, row in enumerate(rows, 1):
        H.equal(row, expected(n, fixed), f'P{n:02}')
    return dict(records=len(rows), kills=sum(len(r['cuts']) for r in rows),
                lateToken=sum(r['outcome'].get('token', False) for r in rows),
                lateInbox=int(rows[2]['jobs']['r1'] == 'received'),
                changedBootCharge=rows[3]['totals']['paid'],
                changedBootRound=int(rows[4]['stored']),
                fabricatedLate=int(rows[5]['events'][-1][0] == 'late'))


def negative(rows):
    verify(rows, True)
    patches = [
        (1, ('outcome', 'token'), True), (1, ('totals', 'paid'), 0),
        (2, ('reads', 1), DEADLINE), (2, ('replay', 'token'), True),
        (3, ('jobs', 'r1'), 'received'), (3, ('cuts', 0, 'exit'), 0),
        (3, ('replay', 'kind'), 'received'), (4, ('totals', 'unknownCost'), 0),
        (4, ('switched',), False), (5, ('control',), 2), (5, ('stops',), [START]),
        (6, ('reads', 0), START), (6, ('events', 2, 0), 'late'),
    ]
    for n, path, value in patches:
        changed = deepcopy(rows)
        target = changed[n - 1]
        for k in path[:-1]:
            target = target[k]
        if isinstance(target, dict):
            assert target.get(path[-1]) != value
        else:
            assert target[path[-1]] != value
        target[path[-1]] = value
        try:
            verify(changed, True)
        except AssertionError:
            continue
        raise AssertionError((n, path, 'accepted mutation'))
    return len(patches)
