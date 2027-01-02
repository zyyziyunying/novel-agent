"""Recompute D01–D72 from the registered transitions and the H8.3 wire."""
from functools import lru_cache
import json
from pathlib import Path
import runpy
from types import SimpleNamespace

if not __debug__:
    raise RuntimeError('Enable assertions when checking the matrix')

HERE = Path(__file__).resolve().parent
PLAN = json.loads((HERE / 'clock.json').read_bytes())
R3 = HERE.parent / '2027-01-01-h8-r3'
H = SimpleNamespace(**runpy.run_path(str(R3 / 'historycheck.py')))
WIRE = runpy.run_path(str(R3 / 'timecheck.py'))['wire']()
START, ACTIVE, LIFE, CAP = 1000, 180000, 86400000, 245760
DAY = START + LIFE
BUSY, INVALID, EXPIRED = 'checkpoint_busy', 'draft_conflict', 'expired'


def _control(t, fixed):
    op, waiting = t['op'], t['prior'] == 'waiting'
    steps = dict(none=[], replay=['enable'] * 2, repeat=['enable'], reselect=['reselect'],
                 repeatCancel=['enable'], disableEnable=['disable', 'enable'],
                 wrongEpoch=[INVALID], conflict=['enable', 'request_conflict'])[op]
    disabled = op == 'disableEnable'
    first = int(not fixed and op in ('replay', 'conflict'))
    bumped = not fixed and op in ('repeat', 'repeatCancel')
    sealed = disabled or op in ('reselect', 'repeatCancel')
    row = dict(initialEpoch=first, steps=steps, epoch=first + int(bumped) + 2 * disabled,
               oldBlocked=INVALID if disabled or bumped or op == 'reselect' else None,
               enabled=True, add=INVALID if disabled else 'add',
               closedAt=START if sealed else None, calls=int(waiting))
    if not disabled:
        duration = 7200000
        # Surviving active siblings keep consuming shared execution.
        expired = not sealed and not waiting
        row.update(ask='waiting', activeMs=duration * expired,
                   waitMs=duration * (1 + (not sealed and waiting)),
                   recover=EXPIRED if expired else 'recover', reply=EXPIRED if expired else 'ready',
                   advance=EXPIRED if expired else 'waiting', generation=int(not expired))
        if op == 'repeatCancel':
            row['cancel'] = 'cancel'
        row['calls'] += 1 + (not expired)
    return row


@lru_cache(maxsize=None)
def _units(left=60000, *, secondary=False, delegate=False, child=False, schedule=False):
    task = WIRE.make_task(dict(grants=['read', 'edit'] + ['delegate'] * delegate,
                               instruction='核实姓名，只据授权材料拟稿。' + '\n补充：补充。' * secondary,
                               target=1, permission=1, observer=None),
                          [WIRE.location(WIRE.prose(2, 'v2', WIRE.PLAN['first']))], child)
    if not schedule:
        task['scope'] = WIRE.EMPTY_SCOPE if child else dict(kind='prose', first=2, last=2, until=100)
    tail = dict(tools=12, decisions=10 - child, readUnitsPerQuery=4096, time=left)
    return WIRE.wire_units(task, [], tail, child)


def _output(what):
    return 4 * WIRE.units(WIRE.encode(what))


def _ledger(active, wait, paid, count, reserved=0, unknown=0):
    return dict(activeMs=active, waitMs=wait, paid=paid, requests=count,
                reserved=reserved, unknownCost=unknown, feeLeft=CAP-paid-reserved-unknown)


def _cost(kind, secondary=False):
    schedule = kind == 'cancelChild'
    command = dict(reply=dict(kind='ask', text='保留信封状态吗？' if secondary else '如何写这句？'),
                   cancelChild=H.DECISIONS['first'], settle=H.DECISIONS['tool'])
    return 0 if kind == 'start' else (
        _units(1000 if secondary else 60000, secondary=secondary,
               delegate=schedule, schedule=schedule) + _output(command[kind]))


def _claim(t, fixed):
    tail, delta, life = t['tail'], t['delta'], t['limit'] == 'life'
    direct = t['kind'] == 'reply'
    sibling = life and not direct
    end = START + (LIFE if life else ACTIVE)
    tick = end + delta
    ok = delta < 0
    # R3's work transaction checks the last sample only after settlement.
    granted = ok or (not fixed and tail != 'settle')
    count = int(sibling) + int(tail != 'start')
    paid = _cost(tail, sibling)
    if sibling:
        paid += (_units(delegate=tail == 'cancelChild')
                 + _output(H.DECISIONS['ask']))
    active = (1 if direct else 1000 if sibling else ACTIVE) + delta
    wait = LIFE - 1 if direct else LIFE + delta if sibling else 0
    cursor = dict(start=1, settle=4, cancelChild=5, reply=5)[tail]
    gen = int(direct or granted)
    claim = dict(phase='ready', request='step' if direct else 'restore', token=True, cursor=cursor)
    if not direct:
        claim['op'] = 'recover'
    original = claim if granted else dict(error=EXPIRED)
    replay = original
    if direct and not granted:
        replay = dict(phase='ready', request='step', historical=True, token=False, cursor=cursor)
    # R4 arms on the final publication guard. R3 starts three samples earlier
    # for claims and one earlier for the direct reply. Failed claims also
    # re-read the clock to prove permanent expiry before archiving.
    reads = [] if fixed else [end-1] * (1 if direct else 3)
    reads += [tick] * (1 if granted else 2)
    return dict(reads=reads, until=end, outcome=original, replay=replay, floor=tick, before=int(direct),
                tail=tail, owner=bool(gen), blocked=None if ok else EXPIRED, generation=gen,
                linked=cursor, cursor=cursor, totals=_ledger(active, wait, paid, count),
                beforeCalls=0, advance='waiting' if ok else EXPIRED, calls=int(ok),
                afterGeneration=gen, afterOwner=False, answers=int(tail == 'reply'))


def _initial(t, fixed):
    op, switched = t['op'], t['switchBoot']
    reject = switched and fixed
    sessions = []
    if op != 'start':
        state = 'running' if reject else dict(add='running', retry='superseded', correct='cancelled')[op]
        sessions.append(['g', state])
    if not reject:
        sessions.append(['g' if op == 'start' else 'b', 'running' if switched else 'waiting'])
    return dict(op=op, outcome=EXPIRED if reject else op, switched=switched, stored=not reject,
                owner=None if reject else True, blocked=EXPIRED if switched and not reject else None,
                advance=None if reject else EXPIRED if switched else 'waiting',
                sessions=sessions, calls=int(not switched), links=len(sessions),
                targets=[1 + int(op == 'correct' and not reject)] if sessions else [])


def _dispatch(t, fixed):
    point, fault = t['point'], t['fault']
    boot, normal = fault == 'boot', fault == 'none'
    life, active = fault == 'life', fault == 'active'
    sent = normal or point == 'sent' or (boot and not fixed)
    at = DAY-1000 if life else START + ACTIVE//2 - 1 if active else START
    elapsed = dict(single=60000, life=1000, active=1).get(fault, 0)
    prior = _cost('reply') if life else 0
    wait = LIFE-1000 if life else 0
    spent = ACTIVE-2 if active else 0
    left = min(60000, DAY-at, ACTIVE-spent)
    size = _units(left, secondary=life)
    charge = size + 8192
    entries = []
    if normal or (boot and not fixed and point == 'sent'):
        entries.append(dict(at=at, boot='changed' if boot else 'test-boot',
                            reads=2 if point == 'sent' else 6))
    events = [['start', DAY-1000 if life else START], ['reserve', at]]
    if sent:
        events.append(['sent', at])
    if normal:
        events.append(['settle', at])
    paid = prior + (size + _output(dict(kind='ask', text='如何？'))) * normal
    totals = _ledger(spent + elapsed * (1 + active), wait + elapsed * life, paid, int(life)+1,
                     reserved=charge if not sent else 0, unknown=charge if sent and not normal else 0)
    return dict(reads=(10 if point == 'sent' else 14) if normal else 3 if boot and not fixed else 2,
                switched=boot, before=_ledger(spent, wait, prior, int(life)),
                entries=entries, events=events, outcome='waiting' if normal else EXPIRED,
                replay='waiting' if normal else BUSY, totals=totals, owner=False, generation=1,
                linked=2 if boot and not fixed and point == 'reserve' else len(events),
                phase='waiting' if normal else 'unknown' if sent else 'ready', cursor=len(events),
                reservation=dict(inner=size, at=at, until=at+left, charge=charge))


def _late(t, fixed):
    child, whole, delay = t['run'] == 'r1', t['op'] == 'cancel', t['delay']
    events = [['start', START]]
    if child:
        events += [[k, START] for k in ('reserve', 'sent', 'settle')]
    events += [['reserve', START], ['sent', START]]
    if not whole:
        events.append(['cancelChild', START+17])
    events.append(['late', START+17+delay])
    paid = _cost('cancelChild') if child else 0
    duration = 17 if whole and fixed else 17+delay
    return dict(op=t['op'], run=t['run'], control=t['op'], delayMs=delay,
                activeAtCancel=17, activeBeforeReturn=17 if whole else duration,
                outcome=EXPIRED if 17+delay >= 60000 else INVALID, calls=1,
                events=events, end=START+17 if whole else None, activeMs=duration, budgetMs=duration,
                unknown=_units(delegate=True, child=child) + 8192,
                paid=paid, requests=1+child, received=False, replay=BUSY,
                correction='correct', freshStep=BUSY, newCalls=0)


def verify(rows, fixed):
    assert type(fixed) is bool and len(rows) == 216
    assert list(PLAN) == [f'D{n:02}' for n in range(1, 73)]
    checks = dict(control=_control, claim=_claim, reply=_claim, initial=_initial,
                  dispatch=_dispatch, late=_late)
    for i, row in enumerate(rows):
        key = f'D{1+i%72:02}'
        t = PLAN[key]
        expected = dict(id=key, sample=1+i//72, cuts=[], automatic=0,
                        revision=0, drafts=0, **checks[t['kind']](t, fixed))
        H.equal(row, expected, key)
    return dict(records=len(rows), kills=0,
                expiredToken=sum(bool(r.get('outcome', {}).get('token')) for r in rows
                                 if r.get('blocked') == EXPIRED and isinstance(r.get('outcome'), dict)),
                wrongBootCalls=sum(len(r['entries']) for r in rows if r.get('switched') and 'entries' in r))
