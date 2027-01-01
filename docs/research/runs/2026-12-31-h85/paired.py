"""Offline verification of the H8.5 paired author runs and G12 stories."""
import hashlib
import json
import runpy
from collections import Counter
from pathlib import Path
from statistics import median
from types import SimpleNamespace

if not __debug__:
    raise RuntimeError('This verifier requires Python assertions')

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]


def frozen_helpers():
    # The pinned Python reducers reconstruct observations and command charges.
    # They run without launching Dart or opening any author database.
    prior = HERE.parent / '2026-12-31-h84'
    manifest = (prior / 'SHA256SUMS').read_bytes()
    assert hashlib.sha256(manifest).hexdigest() == 'aa15b5a676c1bb1dc2909d67f95d9c057931d19b05b659b7342dd4eb26b1d8a7'
    for line in manifest.decode().splitlines():
        expected, name = line.split(None, 1)
        assert hashlib.sha256((ROOT / name).read_bytes()).hexdigest() == expected, name
    return SimpleNamespace(**runpy.run_path(str(prior / 'verify.py')))


R = frozen_helpers()
H = R.H83
same, check, number = R.same, R.check_fields, R.number
encode, digest, units = H.encode, H.digest, H.units
BOOK = H.PLAN
PLAN = json.loads((HERE / 'cases.json').read_text(encoding='utf-8'))
RULE = PLAN['pair']
SHORT = {
    'direct': 'draft', 'namesake': 'gap', 'memory': 'gap', 'privateNoise': 'gap',
    'accept': 'done', 'reject': 'rejected', 'revoke': 'revoked', 'correct': 'superseded',
}
CUTS = RULE['points']
assert CUTS == R.PLAN['points'][:16]
PAIRS = [(g, name) for g in ('G05', 'G06', 'G07', 'G08') for name in PLAN['groups'][g]]
assert [name for _, name in PAIRS] == list(SHORT)
PAIRS.extend(('G11', p) for p in CUTS)
STORY = PLAN['groups']['G12']
assert len(STORY) == 5 and PLAN['samples'] == 3
STAGES = ['search', 'spawn1', 'spawn2', 'r2', 'wait2', 'r1', 'wait1', 'ask', 'draft']
TICK = RULE['durationMs']
check(RULE, chapters=101, selection=BOOK['selection'], session=10, tools=12, goal=32,
      input=16384, output=2048, durationMs=10000, maxInputPercent=105)
COMMON_BUDGET = 'requests input output tools held unknown'.split()


def profile_for(name):
    if name in ('direct', 'namesake'):
        return 'first'
    if name in ('memory', 'privateNoise'):
        return 'memory'
    return 'opposite'


def control(name):
    if name == 'direct':
        return [R.SEARCH, R.DRAFT], ['search', 'draft']
    if name == 'namesake':
        return [R.SEARCH, dict(kind='ask', text='没有可用证词，请补充依据。')], ['search', 'gap']
    if name in ('memory', 'privateNoise'):
        return R.interactions('R10', 'observer', 'memory'), ['knowledge', 'gap']
    if name == 'revoke':
        return R.CONTROL[:8], STAGES[:8]
    return R.CONTROL, STAGES


class PairLedger(R.Ledger):
    """Check both arms using the same pins, command script and 10 s deadline."""

    def __init__(self, row):
        self.name = row['case']
        self.clock = row.get('clock')
        super().__init__(profile_for(self.name))
        self.expected, self.stages = control(self.name)
        self.modern = row['arm'] == 'h8'
        self.trace = row['trace']
        self.observed = []
        self.spent = Counter(actors=0, schedules=0, callbacks=0, units=0, normalized=0)
        self.norm = 0
        self.released = False
        if self.name == 'namesake':
            text = '陈默是第2幅画的同名人物。'
            self.passages = [(H.prose(2, 'v2', text), text)]

    def _reserve(self, run, data):
        assert self.phase == 'ready' and self.hold is None
        index = len(self.frames)
        child = run != 'lead'
        assert index + int(child) < R.LIMIT['session']
        schedule = self.expected[index]['kind'] == 'delegate'
        stage = self.stages[index]
        assert run == (stage if stage in ('r1', 'r2') else 'lead')
        assert not child or self.jobs[run] == 'ready'
        # The unsent H7 reservation has no callback. Its exact time was
        # private. Bound the possible digit count by adjacent event times.
        unsent = self.name == 'reserve' and not self.released
        invoked = not unsent and (not self.modern or not schedule)
        if invoked:
            trace = self.trace[self.spent['callbacks']]
            check(trace, stage=stage, run=run)
        tail = dict(tools=R.LIMIT['tools'] - self.tools, decisions=R.LIMIT['session'] - index,
                    readUnitsPerQuery=4096, time=0)
        catalog = [H.location(p) for p, _ in self.passages if p['source'] == 'prose']
        task = H.make_task(self.task, catalog, child)
        history = [] if child else self.history
        outer = H.wire_units(task, history, tail, child)
        if self.modern:
            clock = data['remaining']['time']
        elif invoked:
            clock = trace['time']
        else:
            width = number(data['units']) - outer + 1
            assert 1 <= width <= len(str(TICK))
            clock = max(TICK - self.last, 10 ** (width - 1))
            assert len(str(clock)) == width
        assert TICK - self.last <= number(clock) <= TICK - self.previous
        digits = len(str(clock)) - 1
        check(data, action=index + 1, units=outer + digits)
        assert data['units'] <= R.LIMIT['primary']
        old = 0 if child else self.materialized
        total = sum(units(h['quote']) for e in history
                    for h in e.get('observation', {}).get('matches', []))
        shown = [h['ref'] for e in history for h in e.get('observation', {}).get('matches', [])]
        self.norm = outer
        if self.modern and not schedule:
            scope = H.EMPTY_SCOPE if child else self.task['scope']
            task = dict(task, scope=scope)
            self.norm = H.wire_units(task, history, tail, child)
        assert self.norm + digits <= self.cap
        view = digest(dict(task, history=history, remaining=tail))
        if invoked:
            same(trace, dict(stage=stage, run=run, units=self.norm + digits,
                             normalized=self.norm, view=view, time=clock), 'fixture wire')
        actual = self.norm + digits
        charge = actual + R.LIMIT['outRate'] * R.LIMIT['singleOutput']
        reserved = dict(action=index + 1, units=outer + digits, run=run, at=self.last, until=TICK,
                        inner=0 if schedule else actual, view=None if schedule else view, ranges=[],
                        visible=[] if schedule else shown, charge=charge,
                        originalUnits=total - old, hydratedUnits=old)
        if self.modern:
            public = dict(reserved, remaining=dict(tail, time=clock), request=self.requests)
            del public['run']
            same(data, public, 'H8 reservation')
            assert self.paid + charge <= R.LIMIT['fee']
        else:
            H.fields(data, 'action units request')
        self.hold = reserved
        self.sent = False

    def apply(self, event):
        at, kind, data = event['at'], event['kind'], event['data']
        assert number(at) < TICK
        if self.cursor == 0:
            same(event, dict(seq=1, at=at, kind='start', run='lead',
                             data=dict(start=0, until=TICK, limit=10,
                                       **({'windowLimit': self.cap} if self.modern else {}))),
                 'session opening')
            self.cursor, self.start, self.last = 1, 0, at
            return
        self.previous = self.last
        assert kind in ('reserve', 'sent', 'release', 'settle', 'received', 'reply')
        if kind == 'reply':
            same(data['author'], R.REPLY, 'author answer')
        if not self.modern and kind in ('reserve', 'reply'):
            assert 'request' not in data
            # H7 has no request IDs. This local ordinal allows the prior
            # event reducer to enforce identical ordering without granting
            # credit for a replay receipt in the H7 control.
            event = dict(event, data=dict(data, request=self.requests + 1))
        if kind == 'sent':
            schedule = self.hold['view'] is None
            invoked = not self.modern or not schedule
            self.spent.update(actors=int(not schedule), schedules=int(schedule),
                              callbacks=int(invoked), units=self.hold['inner'] or self.hold['units'],
                              normalized=self.norm)
            self.observed.append((event['run'], self.stages[len(self.frames)], self.norm))
        if kind == 'release':
            assert self.name == 'reserve' and not self.released and self.cursor == 2
            self.released = True
        if kind == 'settle':
            same(data['decision'], self.expected[len(self.frames)], 'authorized decision')
        super().apply(event)

    def snapshot(self, snapshot):
        budget = self.budget()
        if self.modern:
            self.check_snapshot(snapshot)
            assert self.last <= number(snapshot['asOf']) < TICK
            new, close = self.clock['newAt'], self.clock['closedAt']
            if self.name == 'revoke':
                assert self.last <= number(close) <= snapshot['asOf']
            else:
                assert close is None
            totals = self.totals(close if close is not None else snapshot['asOf'])
            if self.name in ('correct', 'correctAfter'):
                assert self.last <= number(new) <= snapshot['asOf']
                totals['activeMs'] += snapshot['asOf'] - new
            else:
                assert new is None
            same(snapshot['totals'], totals, 'goal accounting')
        else:
            H.fields(snapshot, 'phase cursor linked owner attempts budget consumed refs jobs '
                     'generation revision target calls' + (' blocked' if 'blocked' in snapshot else ''))
            check(snapshot, attempts=len(self.frames), cursor=self.cursor,
                  phase='unknown' if self.sent else self.phase,
                  budget={k: budget[k] for k in COMMON_BUDGET}, refs=list(self.sources),
                  jobs=self.jobs, consumed=self.consumed)
        same(snapshot['calls'], self.spent['callbacks'], 'observed callbacks')


def original_grant(book):
    pins = [dict(p) for p, _ in book.passages]
    if book.profile == 'memory':
        # The memory key includes both the effective node and the original
        # chapter evidence. Private changes to c11 cannot affect this prefix.
        parent = None
        for n in (1, 2):
            parent = 'node-' + digest(['ferry', 'mem', n, parent, f'v{n}', 'chapter-events-v1'])
        evidence = dict(start=0, end=units(BOOK['first']), text=BOOK['first'])
        pins[0].pop('observer')
        pins[0].update(id='c2', origin=digest([parent, 0, 'v2', evidence]))
    return dict(instruction=book.task['instruction'], grants=book.task['grants'],
                observer=book.task['observer'], pins=pins, **book.task['scope'])


def expected_result(name):
    if name in SHORT:
        return SHORT[name]
    if name in R.PLAN['unknown']:
        return 'blocked'
    return 'superseded' if name == 'correctAfter' else 'done'


def draft_for(book, result):
    if book.phase != 'done':
        return None
    uses = book.result.get('uses', [])
    status = {'done': 'accepted', 'rejected': 'rejected'}.get(result)
    if book.name == 'correct':
        status = 'pending'
    return dict(fragment=BOOK['B'], sources=list(book.sources.values()),
                cited=[dict(book.sources[ref], ref=ref) for ref in book.result['refs']],
                reports=[dict(run=u['run'], text=book.reports[u['run']]['text'],
                              use=u, sources=[]) for u in uses],
                status=status, valid=result in ('draft', 'rejected'))


def snapshots(row, book, result):
    name = row['case']
    first, restored, final = (row[k] for k in ('first', 'restored', 'final'))
    conflict = result in ('revoked', 'superseded')
    denied = conflict or result == 'blocked'
    crashed = name in CUTS
    revision = {'acceptBefore': 1, 'acceptDuring': 1, 'acceptAfter': 2, 'correct': 1}.get(name, 0)
    target = 2 if result == 'superseded' else 1
    if crashed:
        stage, hook = R.CUTS.get(name, 'search/' + name).split('/', 1)
        check(row, exit=-9, cut=dict(stage=stage, hook=hook))
    else:
        check(row, exit=0, cut=None)
    reopened = crashed or conflict
    restore = False
    receipts = dict(registered=result in ('done', 'rejected') or name == 'correct',
                    accepted=result == 'done', rejected=result == 'rejected',
                    reused=result in ('done', 'rejected'))
    if denied:
        receipts['denied'] = 'draft_conflict' if conflict else 'unknown'
    if reopened:
        assert number(row['reopenUs']) > 0
        cursor = R.CURSORS[name] if crashed else 27 if name == 'revoke' else 31
        restore = not denied and (cursor < 31 or name == 'draft')
        advanced = cursor + int(name in ('reserve', 'reported'))
        check(first, cursor=cursor, linked=cursor - int(name in R.BEHIND), generation=0,
              revision=revision, target=target, owner=False)
        check(restored, cursor=advanced, linked=advanced, generation=int(restore),
              revision=revision, target=target, owner=restore, calls=first['calls'])
        if book.modern:
            assert first['asOf'] <= restored['asOf'] <= final['asOf']
            if restore:
                receipts.update(verifiedUnits=units(BOOK['first']) if first['attempts'] else 0,
                                verifiedFrames=first['attempts'])
    else:
        check(row, first=None, restored=None, reopenUs=0)
    same(row['receipts'], dict(receipts, restore=restore), 'control receipts')
    end = 2 if result in ('done', 'rejected') else 1 if book.profile == 'memory' else revision
    check(final, cursor=len(row['events']), linked=len(row['events']), revision=end,
          target=target, owner=restore or not reopened, generation=int(restore))
    views = [first, restored, final] if reopened else [final]
    for s in views:
        reason = None
        if result == 'blocked':
            reason = 'unknown'
        elif conflict or s['revision'] == 2 and result == 'done':
            reason = 'draft_conflict'
        same(s.get('blocked'), reason, 'continuation guard')
    return views


def check_pair(row):
    name, arm = row['case'], row['arm']
    assert arm in ('h7', 'h8')
    H.fields(row, 'arm sample id case exit cut reopenUs result first restored final receipts '
             'source trace events used draft body' + (' clock' if arm == 'h8' else ''))
    if arm == 'h8':
        H.fields(row['clock'], 'closedAt newAt')
    book = PairLedger(row)
    result = expected_result(name)
    check(row, result=result, source=original_grant(book))
    views = snapshots(row, book, result)
    for e in row['events']:
        book.apply(e)
        for snapshot in views:
            if snapshot['cursor'] == book.cursor:
                book.snapshot(snapshot)
    same(book.sent, result == 'blocked', 'held dispatch')
    same(book.released, name == 'reserve', 'release before retry')
    same(book.decisions, [] if book.sent else book.expected, 'completed decisions')
    assert book.hold is None or book.sent
    assert len(book.trace) == book.spent['callbacks']
    assert book.spent['actors'] + book.spent['schedules'] <= RULE['session']
    same(row['used'], dict(book.spent, output=book.output), 'sent inputs and known responses')
    same(row['draft'], draft_for(book, result), 'work draft and evidence')
    same(row['body'], H.body(BOOK['B']) if result == 'done' else BOOK['original'],
         'chapter outside the selection')
    return book


def semantic(row):
    # Compare common facts, including invalidations, independent reports,
    # actual evidence and delivery decisions. Generation and claim timing
    # differ deliberately after a process interruption.
    final = row['final']
    return dict(source=row['source'], draft=row['draft'], body=row['body'], result=row['result'],
                final={k: final.get(k) for k in (
                    'attempts', 'phase', 'refs', 'consumed', 'jobs', 'target', 'revision', 'blocked')},
                decisions=[(e['run'], e['data']) for e in row['events'] if e['kind'] == 'settle'],
                replies=[e['data']['author'] for e in row['events'] if e['kind'] == 'reply'])


# G12 starts in the same 102-chapter work. A and B share an authority, the
# memory question and the final authorization each start from a clean slate.
CHAPTERS = 102
BASE_REV = 2 + CHAPTERS   # rebuild, add condition, verify each chapter
SAVE_REV = BASE_REV + 2   # register B, edit c2
START = 1000
AFTER_FOLD = START + 30_000
AFTER_EDIT = AFTER_FOLD + 7_200_000
AFTER_REVIEW = AFTER_EDIT + 7_200_000
FINAL_LINE = '阿岚见林舟欲言，放下船桨。'


def story_actions(name):
    early, gap, undo = name.startswith('early'), name == 'lateAsk', name.endswith('Undo')
    revision = 0
    events = []

    def record(op, request, replay=False, **data):
        nonlocal revision
        if op not in ('start', 'add', 'revoke'):
            revision += 1
        if isinstance(request, int):
            request = f'req-{request}'
        if op in ('start', 'add', 'revoke', 'register', 'acceptProposal', 'rejectProposal') or replay:
            data.update(reused=False)
        event = dict(op=op, request=request, revision=revision, **data)
        events.append(event)
        if replay:
            events.append(dict(event, reused=True))

    record('rebuildMemory', 1)
    record('addCondition', 2)
    for n in range(CHAPTERS):
        record('verifyDependencies', n + 3)
    record('start', 'g', root='g', session='g')
    record('add', 'b', root='g', session='b', priorSession='g')
    # 13 decisions, a claim and one reply precede the first registration.
    pending = f'proposal-{revision + 1}'
    record('register', 120, root='g', proposal=pending, draftSession='b', round=1)
    record('saveChapter', 121)
    # Three rejected operations leave request number gaps only.
    record('revoke', 125, root='g')
    record('rejectProposal', 126, proposal=pending)
    record('rebuildMemory', 127)
    if early:
        record('resolveImpact', 128)
    record('start', 'memory', root='memory', session='memory')
    record('revoke', 130 + int(early), root='memory')
    record('start', 'new', root='new', session='new')
    if not gap:
        seq = 134 + int(early)
        proposal = f'proposal-{revision + 1}'
        record('register', seq, replay=True, root='new', proposal=proposal, draftSession='new', round=1)
        record('acceptProposal' if undo else 'rejectProposal', seq + 1, replay=True, proposal=proposal)
        if undo:
            record('rebuildMemory', seq + 2)
            record('restoreVersion', seq + 3, replay=True)
    return events


def story_outcome(name):
    early, gap, undo = name.startswith('early'), name == 'lateAsk', name.endswith('Undo')
    revised = BOOK['first'] + '那时信还封着。' if early else BOOK['sealed']
    late = BOOK['late']
    retelling = units(late[:late.index('转告阿岚')])
    witness = units(late[:late.index('船夫')])
    assert witness > retelling
    waits = [dict(stage='fold', at=START, ms=30_000, calls=12),
             dict(stage='edit', at=AFTER_FOLD, ms=7_200_000, calls=13)]
    expected = dict(
        early=early, version=f'version-{SAVE_REV}', revised=digest(revised),
        retelling=retelling, witness=witness, reviewed=[2] if early else [],
        old=['draft_conflict'] * 4, waits=waits,
        memory=dict(fact=digest(H.fact_text(not early)), observer='林舟', privateHits=0, prose='denied'),
        phase='waiting' if gap else 'done', status='waiting', coverage=[102, 1, 102],
        condition=['met'], reviews=[], reextracted=[2],
        final=digest(BOOK['original']), next=digest(FINAL_LINE))
    if gap:
        return expected
    waits.append(dict(stage='review', at=AFTER_EDIT, ms=7_200_000, calls=17))
    expected.update(replayed=True)
    if undo:
        fragment = BOOK['earlyC' if early else 'C']
        expected.update(accepted=digest(H.body(fragment)), status='accepted', restoreReplayed=True,
                        reviews=[102], afterUndo=[102], condition=['met', 'missing', 'met'],
                        reextracted=[2, 101], blocked='review_required')
        expected['coverage'].extend([100, 102, 102])
    else:
        expected.update(status='rejected', blocked='draft_conflict')
        expected['coverage'].append(102)
    return expected


def story_task(name, sid):
    if sid in ('g', 'b'):
        task = dict(R.OLD['add']['sessions'][int(sid == 'b')],
                    scope=dict(kind='prose', first=2, last=7, until=100))
        pins = []
        for n in (2, 4, 5, 6, 7):
            content = BOOK['first'] if n == 2 else f'陈默这个名字也出现在第{n}幅画中。'
            text = ('潮' * 256 + content).ljust(900, '雨')
            pins.append((H.prose(n, f'v{n}', text, 192, 639), H.slice16(text, 192, 639)))
        moves = [dict(kind='tool', name='read', args=H.location(p)) for p, _ in pins]
        if sid == 'b':
            moves.append(dict(kind='ask', text='保留姓名吗？'))
        moves.append(dict(R.DRAFT, text=BOOK['B' if sid == 'b' else 'A']))
        return task, pins, moves
    case = 'early' if name.startswith('early') else 'lateGap' if name == 'lateAsk' else 'lateLimited'
    task = R.OLD[case]['sessions'][-2 if sid == 'memory' else -1]
    pins = H.passages_for(dict(id='A08', case=case, actions=[dict(op='saveChapter', revision=SAVE_REV)]),
                          task, SAVE_REV)
    return task, pins, [f['decision'] for f in task['frames']]


def check_story(row):
    H.fields(row, 'id case sample outcome now automatic calls claims sessions drafts actions')
    name = row['case']
    gap, undo = name == 'lateAsk', name.endswith('Undo')
    check(row, id='G12', calls=17, automatic=0, outcome=story_outcome(name),
          actions=story_actions(name), now=AFTER_EDIT if gap else AFTER_REVIEW)
    same([s['session'] for s in row['sessions']], ['g', 'b', 'memory', 'new'], 'new authorities')
    drafts, books = [], {}
    for s in row['sessions']:
        sid = s['session']
        first = sid in ('g', 'b')
        book = R.Ledger('first')
        book.cap = R.LIMIT['fold']
        book.task, book.passages, decisions = story_task(name, sid)
        header = ['root', 'session', 'parent', 'target', 'permission',
                  'grants', 'observer', 'instruction', 'scope']
        check(s, **{k: book.task[k] for k in header})
        check(s, asOf=row['now'], closedAt=AFTER_EDIT if sid == 'memory' else None,
              generation=int(sid == 'b'), owner=gap and not first, private=True, rebuild=False)
        invalid = sid != 'new' or undo
        same(s.get('blocked'), 'draft_conflict' if invalid else None, 'authority after reopening')
        at = START if first else AFTER_EDIT
        for e in s['events']:
            if e['kind'] == 'reply':
                assert sid == 'b' and book.cursor == 19
                same(e['data']['author'], '保留姓名。', 'answer after claim')
                at = AFTER_FOLD
            if e['kind'] == 'start':
                same(e['data']['start'], at, 'goal origin')
            check(e, at=at, run='lead')
            assert e['kind'] in ('start', 'reserve', 'sent', 'settle', 'reply')
            book.apply(e)
        same(book.decisions, decisions, 'story decisions')
        check(s, linked=book.cursor, frames=book.frames, ranges=book.ranges)
        book.check_snapshot({k: x for k, x in s.items() if k != 'scope'})
        books[sid] = book
        if first:
            assert book.ranges == [[2, 2]] and len(book.sources) == 5
        if book.result is not None:
            revision = BASE_REV if first else SAVE_REV + 2 + int(name.startswith('early'))
            proposal = None if sid == 'g' else f'proposal-{revision + 1}'
            record = R.expected_draft(book, s, revision, proposal,
                                      'reject' if first or not undo else 'undo')
            drafts.append(dict(record, valid=not invalid))
    same(row['drafts'], drafts, 'per-attempt draft and proposal state')
    # B was recovered once at a fully committed question, before the reply.
    b = books['b']
    restored = sum(p['end'] - p['start'] for p in b.sources.values())
    calls = sum(len(book.frames) for book in books.values())
    same(row['calls'], calls, 'observed callbacks')
    same(row['claims'], [dict(session='b', request='req-117', phase='waiting', cursor=19,
                              rebuilt=False, verifiedUnits=restored, verifiedFrames=6, replayed=False)],
         'recovered evidence')
    for s in row['sessions']:
        totals = Counter()
        for other in row['sessions']:
            if other['root'] == s['root']:
                through = other['closedAt'] if other['closedAt'] is not None else row['now']
                totals.update(books[other['session']].totals(through))
        totals['feeLeft'] = R.LIMIT['fee'] - totals['paid']
        assert totals['feeLeft'] >= 0 and totals['requests'] <= R.LIMIT['goal']
        same(s['totals'], totals, 'shared ledger')
    return books


def matrix(h7, h8, story):
    for arm, rows in [('h7', h7), ('h8', h8)]:
        expected = [(arm, n, group, name) for n in range(3) for group, name in PAIRS]
        same(len(rows), len(expected), arm + ' rows')
        same([(r['arm'], r['sample'], r['id'], r['case']) for r in rows], expected,
             arm + ' paired matrix')
    same([(r['sample'], r['id'], r['case']) for r in story],
         [(n, 'G12', name) for n in range(3) for name in STORY], 'G12 matrix')


def timings(rows):
    values = sorted(number(row['reopenUs']) for row in rows)
    return dict(n=len(values), median=median(values),
                p95=values[(95 * len(values) - 1) // 100], maximum=values[-1])


def arm_totals(rows):
    totals = Counter()
    results = Counter()
    for row in rows:
        totals.update(row['used'])
        if row['id'] == 'G11':
            results['unknown' if row['result'] == 'blocked' else row['result']] += 1
    same(results, {k: 3 * v for k, v in RULE['outcomes'].items()}, 'kill outcomes')
    cuts = [r for r in rows if r['id'] == 'G11']
    timing = dict(first=timings(cuts[:16]), warm=timings(cuts[16:]), all=timings(cuts))
    return dict(totals=dict(totals), killResults=dict(results), reopenUs=timing)


def repeatable(row, book):
    normalized = [dict(stage=t['stage'], run=t['run'], view=t['view'], size=t['normalized'])
                  for t in row['trace']]
    return dict(semantics=semantic(row), trace=normalized, receipts=row['receipts'],
                observed=book.observed, steps=[e['kind'] for e in row['events']])


def input_delta(a, b):
    assert number(a) and number(b) and b * 100 <= RULE['maxInputPercent'] * a, (a, b)
    return 100 * (b - a) / a


def verify_pairs(h7, h8):
    by_case = {}
    baseline = {}
    compared = 0
    gains = []
    for old, new in zip(h7, h8):
        name = old['case']
        for row in (old, new):
            record = check_pair(row)
            arm = row['arm']
            normalized = repeatable(row, record)
            same(normalized, baseline.setdefault((arm, name), normalized), 'repeatability ' + name)
            if name == 'privateNoise':
                same(normalized, baseline[arm, 'memory'], 'private material reached reader')
            if name in CUTS and row['result'] == 'done':
                control_run = baseline[arm, 'accept']
                for key in ('semantics', 'trace', 'observed'):
                    same(normalized[key], control_run[key], 'recovered vs uninterrupted ' + key)
        same(semantic(old), semantic(new), 'cross-arm semantic comparison')
        a, b = old['used']['normalized'], new['used']['normalized']
        # Apply the threshold separately, without rounding or trading gains
        # between different tasks. Keep unresolved and replaced attempts in
        # the accounting totals, outside the successful crash comparison.
        comparable = name in SHORT or old['result'] == 'done'
        measure = dict(h7=a, h8=b, result=old['result'])
        if comparable:
            compared += 1
            gains.append(input_delta(a, b))
            measure['deltaPct'] = round(gains[-1], 4)
        same(measure, by_case.setdefault(name, measure), 'cost comparison ' + name)
    assert compared == 3 * (len(SHORT) + RULE['outcomes']['done'])
    return dict(pairs=len(h7), compared=compared, maxIncreasePct=round(max(gains), 4),
                byCase=by_case, h7=arm_totals(h7), h8=arm_totals(h8))


def verify_stories(rows):
    totals = Counter(runs=len(rows))
    prior = {}
    for row in rows:
        books = check_story(row)
        stable = encode({key: value for key, value in row.items() if key != 'sample'})
        assert prior.setdefault(row['case'], stable) == stable, 'nonrepeatable integrated story'
        totals.update(drafts=len(row['drafts']), calls=row['calls'], automatic=row['automatic'],
                      recoveries=len(row['claims']), verifiedUnits=row['claims'][0]['verifiedUnits'],
                      verifiedFrames=row['claims'][0]['verifiedFrames'])
        for book in books.values():
            totals.update(paid=book.paid, unknown=book.budget()['unknown'],
                          normalized=sum(f['inner'] - len(str(f['until'] - f['at'])) + 1
                                         for f in book.frames))
    return dict(totals)


def verify(h7, h8, story):
    """Validate all three JSONL streams and return the verified comparisons."""
    try:
        matrix(h7, h8, story)
        return dict(verify_pairs(h7, h8), story=verify_stories(story))
    except (KeyError, TypeError, ValueError, IndexError, AttributeError, StopIteration) as exc:
        raise AssertionError('invalid paired evidence: ' + str(exc)) from exc
