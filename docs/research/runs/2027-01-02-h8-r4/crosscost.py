"""Independent fee and clock reconstruction for every E/X observation."""
from functools import lru_cache
from pathlib import Path
import runpy
from types import SimpleNamespace

if not __debug__:
    raise RuntimeError('Enable assertions when checking cross-group costs')

R = SimpleNamespace(**runpy.run_path(str(Path(__file__).with_name('ledgerreview.py'))))
W = R.WIRE
GOAL = '核实姓名，只据授权材料拟稿。'
WAIT = 2 * 60 * 60 * 1000
ASK, SEARCH = R.H.DECISIONS['ask'], R.H.DECISIONS['tool']


def task(text, target, grants, catalog, scope):
    context = dict(instruction=text, target=target, permission=1, grants=grants, observer=None)
    return dict(W.make_task(context, catalog, False), scope=scope)


def charge(header, decision, history=()):
    # These histories contain at most one decision. An author answer costs
    # no extra decision or tool but remains part of the next input.
    actions = [entry['decision'] for entry in history if 'decision' in entry]
    tail = dict(decisions=10 - len(actions), tools=12 - sum(a['kind'] == 'tool' for a in actions),
                readUnitsPerQuery=4096, time=R.CALL)
    size = W.wire_units(header, history, tail, False)
    assert 0 < size <= 16384 and R.units(decision) <= 2048
    return size + 4 * R.units(decision)


def balance(*paid, active=0, wait=0, reserved=0, unknown=0):
    used = sum(paid)
    return dict(activeMs=active, waitMs=wait, paid=used, reserved=reserved, unknownCost=unknown,
                requests=len(paid) + int(bool(reserved or unknown)), feeLeft=245760-used-reserved-unknown)


@lru_cache(maxsize=1)
def corrected():
    # seedBook(101) in agent/tool/h7_baseline.dart. R07 only replaces chapters
    # 2, 3, 11 and 101. The correction drops the chapter-2 ticket.
    markers = '，'.join(f'客舟第{i}号' for i in range(1, 81))
    passages = []
    for n in range(100, 92, -1):
        text = (markers if n == 100 else f'渡口第{n}日，船灯次第亮起。').ljust(2000, '水')
        passages.append((W.prose(n, f'v{n}', text), text))
    header = task(R.ANSWER, 2, ['read', 'edit'], [W.location(p) for p, _ in passages],
                  dict(kind='prose', first=93, last=100, until=100))
    search = dict(kind='tool', name='search', args=dict(query='客舟第1号'))
    # All eight locations appear in the task. Two full passages fit the
    # 4,096-unit search budget. Only chapter 100 returns a quote.
    scanned = passages[:4096 // 2000]
    observation = W.observation(search, scanned, 1)
    assert [hit['chapter'] for hit in observation['matches']] == [100]
    observation.update(truncated=True, gap='仅覆盖已读范围，未读到不能证明不存在')
    history = [dict(decision=search, observation=observation)]
    return balance(charge(header, search), charge(header, R.QUESTION, history))


@lru_cache(maxsize=1)
def sibling_costs():
    pin = W.prose(2, 'v2', W.PLAN['first'])
    header = task(GOAL + '\n补充：先问作者。', 1, ['read', 'edit'], [W.location(pin)],
                  dict(kind='prose', first=2, last=2, until=100))
    history = [dict(decision=R.QUESTION), dict(author='只写当时的信封。')]
    return charge(header, R.QUESTION), charge(header, SEARCH, history)


def expected(key, fixed):
    n, cut = int(key[1:]), key.startswith('X')
    if not cut and n <= 4:
        if not fixed:
            return dict(firstFailure=balance())
        return dict(gap=corrected(), end=corrected())
    if n <= (4 if cut else 8):
        ask, search = sibling_costs()
        held = R.cost('lead')
        # Before R4, cancel-first leaves A reserved even after B's claim.
        # At X01 the release starts only when B explicitly recovers.
        stuck = not fixed and n in (5, 6)
        gap = balance(ask, reserved=held)
        closed = gap if stuck or key == 'X01' else balance(ask)
        prior = balance(ask, wait=WAIT, reserved=held if stuck else 0)
        end = prior if stuck else balance(ask, search, wait=WAIT)
        return dict(gap=gap, closed=closed, prior=prior, end=end, other=end)
    if cut and n <= 6:
        settled = (R.cost('lead', SEARCH), R.cost('searched', ASK))
        expired = balance(*settled, active=R.ACTIVE)
        return dict(gap=balance(*settled), committed=expired, end=expired)
    if n <= (8 if cut else 12):
        scheduled = R.cost('first', R.READER)
        return dict(gap=balance(scheduled), end=balance(scheduled, active=R.ACTIVE))
    if not cut:
        sent = balance(unknown=R.cost('lead'), active=17)
        arrival = 17 + 55000
        if n <= 14:
            end = sent if fixed else balance(unknown=R.cost('lead'), active=arrival)
        else:
            end = balance(R.cost('lead', dict(kind='ask', text='请核对。')), active=arrival)
        return dict(sent=sent, closed=end, end=end)
    if n <= 10:
        edit = task(GOAL, 1, ['edit'], [], W.EMPTY_SCOPE)
        return dict(initial=balance(), end=balance(charge(edit, ASK)))
    return dict(gap=balance(), retried=balance(), end=balance(R.cost('lead', ASK)))


def verify(rows, fixed):
    """Check the full grid separately from the behavioral score in crosscheck."""
    assert type(fixed) is bool
    cases = [f'E{n:02}' for n in range(1, 17)]
    if fixed:
        cases.extend(f'X{n:02}' for n in range(1, 13))
    grid = {(key, sample) for key in cases for sample in range(1, 4)}
    assert len(rows) == len(grid) and {(r['id'], r['sample']) for r in rows} == grid
    count = 0
    for row in rows:
        key = row['id']
        want = expected(key, fixed)
        snapshots = {k: v for k, v in row['obs'].items()
                     if isinstance(v, dict) and ('totals' in v or 'events' in v)}
        assert set(snapshots) == set(want), (key, row['sample'], set(snapshots) ^ set(want))
        for stage, totals in want.items():
            R.H.equal(snapshots[stage]['totals'], totals, (key, row['sample'], stage))
            count += 1
    return dict(records=len(rows), snapshots=count)
