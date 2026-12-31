"""Reconstruct the offline H8.4 ledgers, projections and recovery outcomes."""
import argparse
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


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def frozen_helpers():
    # Authenticate the H8.3 verifier before sharing its independent Python
    # implementation of the UTF-16 wire, source pins and synthetic fixtures.
    archive = HERE.parent / '2026-12-31-h83'
    manifest = archive / 'SHA256SUMS'
    assert sha(manifest) == 'd42769e67ac39addaa23e3c0a319f3564797e47a2711c15b7fabcfa98f32cbb0'
    entries = manifest.read_text(encoding='utf-8').splitlines()
    assert len(entries) == 26
    for line in entries:
        checksum, path = line.split(None, 1)
        assert sha(ROOT / path) == checksum, path
    old = SimpleNamespace(**runpy.run_path(str(archive / 'verify.py')))
    old.check_archives()  # 15 prior manifests and 18/30/33 source digests.
    return old


H83 = frozen_helpers()
encode, digest, units = H83.encode, H83.digest, H83.units
BOOK = H83.PLAN
assert sha(HERE / 'cases.json') == 'faaaf396a72b788509ad52902d061b568c41be6e764f272e8ea96c3fa1388951'
PLAN = json.loads((HERE / 'cases.json').read_text(encoding='utf-8'))
LIMIT = PLAN['limits']
CASES = [(group, case) for group, names in PLAN['cases'].items() for case in names]
POINTS = [PLAN['control'], *PLAN['points']]
assert len(CASES) == 38 and len(POINTS) == 23 and PLAN['samples'] == 3
OLD = {row['case']: row for row in H83.read(H83.HERE / 'results.jsonl') if not row['sample']}
CONTROL = [f['decision'] for f in OLD['opposite']['sessions'][0]['frames']]
CONTROL.insert(-1, dict(kind='ask', text='姓名是否保留？'))
REPLY = '保留姓名，写明只是听说。'
TERMINAL = {'done', 'answered', 'failed', 'stopped'}


def options():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--cases', type=Path, default=HERE / 'results.jsonl')
    parser.add_argument('--crash', type=Path, default=HERE / 'crash.jsonl')
    parser.add_argument('--limits', type=Path, default=HERE / 'limits.jsonl')
    parser.add_argument('--detail', action='store_true')
    return parser.parse_args()


def same(actual, expected, what):
    """JSON equality with strict distinctions between numbers and booleans."""
    assert encode(actual) == encode(expected), (what, str(actual)[:300], str(expected)[:300])


def check_fields(record, **expected):
    for key, value in expected.items():
        same(record[key], value, key)


def number(value):
    assert type(value) is int and value >= 0, value
    return value


def project(task, history, remaining, child, limit, folded):
    # The five A04 passages have disjoint locations. Keep the first and the
    # three most recent. The second, once hidden, cannot reappear on reply.
    prior = H83.wire_units(task, history, remaining, child)
    if not folded and limit == 8192 and len(history) >= 5 and prior * 5 >= limit * 4:
        assert not child
        folded = True
    shown, ranges = history, []
    if folded:
        h = history[1]['observation']['matches'][0]
        nav = dict(rule='evidence-2', first=2, last=2,
                   entries=[['read', 1, h['chapter'], h['version'], h['start'], h['end'], h['source']]])
        shown = [history[0], dict(navigationOnly=nav), *history[2:]]
        ranges = [[2, 2]]
    size = H83.wire_units(task, shown, remaining, child)
    assert size <= limit and (not folded or size < prior)
    refs = [h['ref'] for e in shown for h in e.get('observation', {}).get('matches', [])]
    normalized = dict(task, history=shown, remaining=dict(remaining, time=0))
    return size, ranges, refs, digest(normalized)


def passage_set(profile):
    if profile == 'foldDeliver':
        return H83.folded_passages()
    if profile == 'memory':
        return H83.passages_for(OLD[profile], OLD[profile]['sessions'][0], 1)
    if profile == 'correctDraft':
        return []
    source = BOOK['sealed'] if profile == 'downstream' else BOOK['first']
    return [(H83.prose(2, 'v2', source), source)]


def rate(data, output):
    # A fixed schedule has no inner actor wire. Never count both views.
    size = data['inner'] or data['units']
    return size * LIMIT['inRate'] + output * LIMIT['outRate']


class Ledger:
    """Reduce one session from committed events, never from its summary."""

    def __init__(self, profile):
        self.profile = profile
        self.task = OLD[profile]['sessions'][-1 if profile == 'correctDraft' else 0]
        self.passages = passage_set(profile)
        self.cap = LIMIT['fold'] if profile == 'foldDeliver' else LIMIT['primary']
        self.history = []
        self.sources = {}
        self.jobs = {}
        self.reports = {}
        self.consumed = []
        self.frames = []
        self.decisions = []
        self.ranges = []
        self.hold = self.result = None
        self.sent = False
        self.phase = 'ready'
        self.start = self.last = None
        self.active = self.wait = self.materialized = self.inherited_active = 0
        self.paid = self.input = self.output = self.tools = 0
        self.cursor = self.requests = 0

    def _reserve(self, run, data):
        H83.fields(data, 'request action units inner ranges visible view at until charge '
                   'originalUnits hydratedUnits remaining')
        assert self.phase == 'ready' and self.hold is None
        child = run != 'lead'
        if child:
            assert self.jobs[run] == 'ready'
        count = len(self.frames)
        assert count + int(child) < LIMIT['session']
        now = number(data['at'])
        assert now == self.last < data['until']
        proposed = min(now + LIMIT['perCallMs'], self.start + LIMIT['lifetimeMs'],
                       self.last + LIMIT['activeMs'] - self.active - self.inherited_active)
        same(data['until'], proposed, 'deadline')
        tail = dict(decisions=LIMIT['session'] - count, tools=LIMIT['tools'] - self.tools,
                    readUnitsPerQuery=4096, time=proposed - now)
        same(data['remaining'], tail, 'remaining before reservation')
        catalog = [H83.location(p) for p, _ in self.passages if p['source'] == 'prose']
        task = H83.make_task(self.task, catalog, child)
        history = [] if child else self.history
        size = H83.wire_units(task, history, tail, child)
        assert size <= LIMIT['primary']
        old = 0 if child else self.materialized
        total = sum(units(h['quote']) for e in history
                    for h in e.get('observation', {}).get('matches', []))
        if data['view'] is None:
            assert not child and 'collaboration' in task
            inner, ranges, visible, view = 0, [], [], None
        else:
            scope = H83.EMPTY_SCOPE if child else self.task['scope']
            inner, ranges, visible, view = project(dict(task, scope=scope), history, tail,
                                                  child, self.cap, bool(self.ranges))
        check_fields(data, action=count + 1, units=size, inner=inner,
                     ranges=ranges, visible=visible, view=view,
                     originalUnits=total - old, hydratedUnits=old)
        same(data['charge'], rate(data, LIMIT['singleOutput']), 'hold')
        assert self.paid + data['charge'] <= LIMIT['fee']
        assert self.input + size <= LIMIT['input']
        assert self.output + LIMIT['singleOutput'] <= LIMIT['output']
        self.hold = dict(data, run=run)
        self.sent = False

    def _tool(self, d):
        # Recover exact pin and raw event separately. Quote text never needs
        # to be stored in the recovery log.
        assert d not in self.decisions and d['name'] in ('read', 'search', 'knowledge')
        raw = H83.observation(d, self.passages, self.hold['action'])
        logged = dict(raw, matches=[])
        for hit in raw['matches']:
            ref = hit['ref']
            assert ref not in self.sources
            pin = next(p for p, _ in self.passages if H83.location(p) == H83.location(hit))
            self.sources[ref] = pin
            logged['matches'].append(dict(pin, ref=ref))
        return raw, logged

    def _schedule(self, d):
        args = d['args']
        if d['name'] == 'spawn':
            assert args['mode'] == 'fresh' and args['refs'] == []
            run = 'r' + str(len(self.jobs) + 1)
            self.jobs[run] = 'ready'
            return dict(run=run)
        run = args['run']
        assert d['name'] == 'wait' and self.jobs[run] == 'received'
        self.jobs[run] = 'consumed'
        self.consumed.append(run)
        return dict(run=run, report=self.reports[run])

    def _settle(self, run, data):
        hold = self.hold
        assert hold and self.sent and run == hold['run'] and self.last < hold['until']
        d = data['decision']
        kind = d['kind']
        extra = {'tool': ' observation private', 'delegate': ' observation'}.get(kind, '')
        H83.fields(data, 'decision output' + extra)
        if kind == 'tool':
            assert data['private'] is True
        size = units(encode(d))
        assert size <= LIMIT['singleOutput']
        same(data['output'], size, 'decision units')
        assert (kind == 'delegate') == (hold['view'] is None)
        assert (run != 'lead') == (kind == 'report')
        if run == 'lead':
            self.materialized += hold['originalUnits']
            self.ranges = hold['ranges']
        if kind in ('tool', 'delegate'):
            self.tools += 1
            assert self.tools <= LIMIT['tools']
            if kind == 'tool':
                raw, logged = self._tool(d)
            else:
                raw = logged = self._schedule(d)
            same(data['observation'], logged, 'original observation')
            self.history.append(dict(decision=d, observation=raw))
        elif kind == 'report':
            assert self.jobs[run] == 'ready' and run not in self.reports
            assert not d['refs'] and not d['counterRefs']
            self.jobs[run] = 'reported'
            self.reports[run] = d
        elif kind in ('ask', 'wait'):
            self.phase = 'waiting'
            self.history.append(dict(decision=d))
        else:
            self.phase = dict(replace='done', answer='answered', stop='stopped')[kind]
            if kind == 'replace':
                assert 'edit' in self.task['grants']
                assert d['refs'] == ['lead/e1-1'] and set(d['refs']) <= set(hold['visible'])
                assert [u['run'] for u in d.get('uses', [])] == self.consumed
            self.result = d
        self.input += hold['units']
        self.output += size
        self.paid += rate(hold, size)
        frame = {k: hold[k] for k in (
            'run', 'action', 'units', 'inner', 'ranges', 'visible', 'view',
            'at', 'until', 'charge', 'originalUnits', 'hydratedUnits')}
        self.frames.append(dict(frame, output=size, status='settle'))
        self.decisions.append(d)
        self.hold = None
        self.sent = False

    def apply(self, event):
        H83.fields(event, 'seq at kind run data', 'seq at')
        run, kind, data, at = (event[k] for k in ('run', 'kind', 'data', 'at'))
        assert event['seq'] == self.cursor + 1 and self.phase not in TERMINAL
        self.cursor += 1
        if self.cursor == 1:
            assert kind == 'start' and run == 'lead'
            self.start, self.last = number(data['start']), number(at)
            assert self.start <= self.last
            same(data, dict(start=self.start, until=self.start + LIMIT['lifetimeMs'],
                            limit=LIMIT['session'], windowLimit=self.cap), 'session limits')
            return
        assert self.last <= at < self.start + LIMIT['lifetimeMs']
        if self.phase == 'waiting':
            self.wait += at - self.last
        else:
            self.active += at - self.last
        assert self.active + self.inherited_active < LIMIT['activeMs']
        self.last = at
        if kind in ('reserve', 'reply'):
            self.requests += 1
            same(data['request'], self.requests, 'normalized action identity')
        if kind == 'reserve':
            self._reserve(run, data)
        elif kind in ('sent', 'release'):
            assert self.hold and run == self.hold['run'] and not self.sent and not data
            if kind == 'sent':
                assert at < self.hold['until']
                self.sent = True
            else:
                self.hold = None
        elif kind == 'settle':
            self._settle(run, data)
        elif kind == 'late':
            assert self.hold and self.sent and run == self.hold['run']
            assert at >= self.hold['until']
            same(data, dict(output=units(encode(dict(kind='ask', text='保留什么？')))), 'late')
        elif kind == 'received':
            assert self.hold is None and self.jobs[run] == 'reported' and not data
            self.jobs[run] = 'received'
        else:
            assert kind == 'reply' and run == 'lead' and self.phase == 'waiting'
            H83.fields(data, 'request author')
            assert self.hold is None and data['author']
            self.history.append(dict(author=data['author']))
            self.phase = 'ready'

    def budget(self):
        # The unresolved request holds its entire input and output envelope.
        pending = int(self.hold is not None)
        held = self.hold['units'] if pending else 0
        charge = self.hold['charge'] if pending else 0
        return dict(requests=LIMIT['session'] - len(self.frames) - pending,
                    input=LIMIT['input'] - self.input - held,
                    output=LIMIT['output'] - self.output - LIMIT['singleOutput'] * pending,
                    tools=LIMIT['tools'] - self.tools,
                    held=held + LIMIT['singleOutput'] * pending,
                    unknown=int(self.sent), paid=self.paid,
                    reserved=0 if self.sent else charge, unknownCost=charge if self.sent else 0,
                    activeMs=self.active, waitMs=self.wait, feeLeft=LIMIT['fee'] - self.paid - charge)

    def totals(self, as_of):
        budget = self.budget()
        totals = {k: budget[k] for k in ('paid', 'reserved', 'unknownCost', 'feeLeft',
                                          'activeMs', 'waitMs')}
        totals['requests'] = LIMIT['session'] - budget['requests']
        if as_of is not None and self.phase not in TERMINAL:
            key = 'waitMs' if self.phase == 'waiting' else 'activeMs'
            totals[key] += max(0, number(as_of) - self.last)
        return totals

    def check_snapshot(self, snapshot):
        fields = 'phase cursor linked owner generation attempts budget totals asOf consumed refs jobs'
        if 'session' in snapshot:
            fields += (' root session parent target permission grants observer instruction '
                       'events frames rebuild private ranges closedAt')
            if 'beforeDamage' in snapshot:
                fields += ' beforeDamage'
        else:
            fields += ' revision target calls'
        H83.fields(snapshot, fields + (' blocked' if 'blocked' in snapshot else ''))
        check_fields(snapshot, attempts=len(self.frames), cursor=self.cursor,
                     phase='unknown' if self.sent else self.phase, budget=self.budget(),
                     refs=list(self.sources), jobs=self.jobs, consumed=self.consumed)
        assert number(snapshot['linked']) <= self.cursor
        number(snapshot['generation'])
        assert type(snapshot['owner']) is bool


# A completed run is start + 9 reservations/sends/settlements +
# 2 reader deliveries + 1 author reply. The cursors identify the last
# durable event, including the one-event gap before linking the work.
CURSORS = {
    'controlRun': 31, 'control': 1, 'beforeReserve': 1, 'reserve': 2,
    'sent': 3, 'inFlight': 3, 'event/settle': 3, 'journal/settle': 4,
    'reported': 13, 'received': 14, 'consumed': 17, 'waiting': 27,
    'draft': 31, 'correctBefore': 31, 'correctAfter': 31,
    'acceptBefore': 31, 'acceptDuring': 31, 'acceptAfter': 31,
    'released': 3, 'claimDuring': 27, 'claimAfter': 27, 'replied': 28,
    'resumedFlight': 30, 'realWait': 27, 'lock': 1,
}
BEHIND = {'journal/settle', 'consumed', 'draft', 'released'}
CLAIMED = {'claimAfter', 'replied', 'resumedFlight', 'lock'}
TRACE = ['search', 'r2', 'r1', 'ask', 'draft']
CUTS = {
    'control': 'start/control', 'reported': 'r2/settle', 'received': 'r2/received',
    'consumed': 'wait2/journal/settle', 'waiting': 'ask/settle', 'realWait': 'ask/settle',
    'draft': 'draft/link', 'correctBefore': 'correct/control_results',
    'correctAfter': 'correct/committed', 'acceptBefore': 'accept/before',
    'acceptDuring': 'accept/author_results', 'acceptAfter': 'accept/committed',
    'released': 'claim/journal/release', 'claimDuring': 'claim/link',
    'claimAfter': 'claim/restored', 'replied': 'reply/committed', 'resumedFlight': 'draft/inFlight',
}


def verification_units(frames):
    # During explicit recovery the search pin is authenticated once. Only
    # this one search ever returned original text on the control path.
    return units(BOOK['first']) if frames else 0


def crash(row):
    point = row['point']
    H83.fields(row, 'sample point exit cut reopenUs result first restored final receipts trace events '
               'frames draft body' + {'realWait': ' waitUs', 'lock': ' lockDenied'}.get(point, ''))
    unknown, corrected = point in PLAN['unknown'], point in PLAN['invalid']
    done = not unknown and not corrected
    claimed = point in CLAIMED
    restore = done and (CURSORS[point] < 31 or point in BEHIND)
    first, resumed, final = (row[k] for k in ('first', 'restored', 'final'))
    start_rev = {'controlRun': 2, 'acceptBefore': 1, 'acceptDuring': 1, 'acceptAfter': 2}.get(point, 0)
    end_rev = 2 if done else 0
    expected_exit = 0 if point in ('controlRun', 'lock') else -9
    stage, hook = CUTS.get(point, 'search/' + point).split('/', 1)
    cut = dict(stage=stage, hook=hook) if expected_exit else None
    check_fields(row, exit=expected_exit, cut=cut,
                 result='blocked' if unknown else 'superseded' if corrected else 'done')
    assert number(row['reopenUs']) > 0
    if point == 'lock':
        assert row['lockDenied'] is True
    if point == 'realWait':
        assert number(row['waitUs']) > 10_000_000
    receipts = dict(claim=claimed, replayed=claimed, restore=restore,
                    registered=done, accepted=done, reused=done)
    if claimed:
        receipts['stale'] = 'checkpoint_busy'
        prior = 0 if point == 'lock' else 8
        receipts.update(priorFrames=prior, priorUnits=verification_units(row['frames'][:prior]))
    if restore:
        n = first['attempts']
        receipts.update(verifiedFrames=n, verifiedUnits=verification_units(row['frames'][:n]))
    if not done:
        receipts['denied'] = 'unknown' if unknown else 'draft_conflict'
    same(row['receipts'], receipts, 'control and proposal receipts')
    calls = sum(CURSORS[point] >= threshold for threshold in (4, 13, 20, 27, 31))
    if point in ('inFlight', 'event/settle', 'resumedFlight'):
        calls += 1
    actual_trace = TRACE if done else TRACE[:calls]
    same(row['trace'], actual_trace, 'durable dispatch order')
    cursor = CURSORS[point]
    released = point in ('reserve', 'released')
    assert len(row['events']) == (cursor if unknown else 31 + 2 * int(released))
    same([e['seq'] for e in row['events'] if e['kind'] == 'release'],
         [3] if released else [], 'release of untransmitted request')
    advanced = cursor + int(point in ('reserve', 'reported'))
    check_fields(first, cursor=cursor, linked=cursor - int(point in BEHIND),
                 calls=calls, owner=False, generation=int(claimed),
                 revision=start_rev, target=1 + int(corrected))
    check_fields(resumed, cursor=advanced, linked=advanced, owner=restore, calls=calls,
                 generation=int(claimed) + int(restore), revision=start_rev, target=first['target'])
    check_fields(final, owner=restore, generation=resumed['generation'], calls=len(actual_trace),
                 revision=end_rev, target=first['target'], linked=len(row['events']),
                 cursor=len(row['events']))
    assert first['asOf'] <= resumed['asOf'] <= final['asOf']

    book = Ledger('opposite')
    for event in row['events']:
        if point != 'realWait':
            same(event['at'], 1000, 'synthetic clock')
        if event['kind'] == 'reserve':
            step = len(book.frames)
            run = {3: 'r2', 5: 'r1'}.get(step, 'lead')
            same(event['run'], run, 'scheduled reader')
            assert (event['data']['view'] is None) == (CONTROL[step]['kind'] == 'delegate')
        book.apply(event)
        if event['kind'] == 'reply':
            same(event['data']['author'], REPLY, 'author reply')
        for snapshot in (first, resumed, final):
            if snapshot['cursor'] == book.cursor:
                book.check_snapshot(snapshot)
                assert snapshot['asOf'] >= book.last
                if point != 'realWait':
                    same(snapshot['asOf'], 1000, 'snapshot clock')
                same(snapshot['totals'], book.totals(snapshot['asOf']), 'goal clock and fees')
                invalid = corrected or snapshot['revision'] == 2
                blocked = 'unknown' if unknown else 'draft_conflict' if invalid else None
                same(snapshot.get('blocked'), blocked, 'continuation eligibility')
    same(book.decisions, CONTROL[:first['attempts']] if unknown else CONTROL, 'control path')
    same(row['frames'], book.frames, 'frame replay')
    if point == 'realWait':
        assert book.wait > 10_000 and row['waitUs'] <= 1000 * (book.wait + 1)
    if unknown:
        assert book.sent and book.hold and row['draft'] is None
        assert book.budget()['unknownCost'] > 0
    else:
        assert book.hold is None and book.phase == 'done'
        expected = OLD['opposite']['drafts'][0]
        proposal = {k: expected[k] for k in ('fragment', 'cited', 'sources', 'reports')}
        same(row['draft'], dict(proposal, status='accepted' if done else None, valid=False),
             'draft, references and independent reports')
    body = H83.body(BOOK['B']) if done else BOOK['original']
    same(row['body'], body, 'UTF-16 selection')
    return book


ASK = dict(kind='ask', text='如何写这句？')
SEARCH = dict(kind='tool', name='search', args=dict(query='陈默'))
DRAFT = dict(kind='replace', text=BOOK['B'], refs=['lead/e1-1'])
DEADLINES = dict(call=LIMIT['perCallMs'], active=LIMIT['activeMs'], total=LIMIT['lifetimeMs'])
DURATIONS = dict(wait30s=30_000, wait2h=7_200_000, near24h=LIMIT['lifetimeMs']-2201,
                 rollback=-1, boot=1000, unavailable=1000, sleep=7_200_000,
                 timeout=LIMIT['perCallMs'], late=LIMIT['perCallMs']+1, transport=5)
for category, duration in DEADLINES.items():
    for delta, suffix in enumerate(('Before', 'At', 'After'), -1):
        DURATIONS[category + suffix] = duration + delta


def expected_outcome(group, name):
    if name in DURATIONS:
        out = dict(duration=DURATIONS[name])
        if group == 'R07' or name in ('callAt', 'callAfter'):
            out.update(error=name if name in ('timeout', 'transport') else 'expired',
                       blocked='unknown')
        elif group == 'R04' or (group == 'R03' and not name.endswith('Before')):
            out.update(blocked='expired')
        return out
    if group in ('R05', 'R06'):
        denied = ['request_conflict'] if name == 'conflict' else ['checkpoint_busy']
        return dict(blocked=denied * (2 if name == 'staleToken' else 1), replayed=name == 'replay')
    if group == 'R08':
        visible = [2, 4, 5, 6]
        if name == 'hidden':
            return dict(before=visible, changed=3, blocked='draft_conflict')
        return dict(before=visible, after=visible, changed=9 if name == 'unrelated' else None)
    if group == 'R09':
        return dict(blocked='draft_conflict', target=2, consumed=[])
    if group == 'R10':
        state = 'active' if name == 'edit' else 'stop' if name == 'stop' else 'revoke'
        out = dict(blocked='draft_conflict', state=state)
        if name == 'observer':
            out.update(observer='林舟', fact=digest(H83.fact_text(False)))
        return out
    if group == 'R11':
        common = dict(replayed=True, final=digest(BOOK['original']))
        if name == 'reject':
            return dict(common, coverage=[101, 101], status='rejected', blocked='draft_conflict')
        common.update(accepted=digest(H83.body(BOOK['C'])), restoreReplayed=True, status='accepted')
        if name == 'undo':
            return dict(common, coverage=[101, 100, 101])
        return dict(common, reviews=[102], afterUndo=[102], reextracted=[101],
                    next=digest('阿岚见林舟欲言，放下船桨。'),
                    coverage=[102, 100, 102, 102], condition=['met', 'missing', 'met'],
                    blocked='review_required')
    if group == 'R12':
        return dict(snapshot=dict(rebuilt=True),
                    gap=dict(blocked='checkpoint_conflict', missing=2),
                    backup=dict(blocked='archived', archived='waiting'),
                    foreign=dict(blocked=['checkpoint_busy', 'checkpoint_conflict']))[name]
    raise KeyError(name)


def profiles(group, name):
    if group == 'R08':
        return ['foldDeliver']
    if group == 'R09':
        return ['opposite', 'correctDraft']
    if name == 'observer':
        return ['first', 'memory']
    if group == 'R11':
        return ['downstream']
    return ['first']


def interactions(group, name, profile):
    if profile == 'memory':
        return [f['decision'] for f in OLD[profile]['sessions'][0]['frames']]
    if profile == 'downstream':
        lookup, draft = OLD[profile]['sessions'][0]['frames']
        return [lookup['decision'], dict(kind='ask', text='保留信封状态吗？'), draft['decision']]
    if profile == 'correctDraft':
        return [dict(kind='ask', text='请提供当前授权下的证据。')]
    if profile == 'opposite':
        return [CONTROL[i] for i in [0, 1, 2, 5]]
    if profile == 'foldDeliver':
        reads = [dict(kind='tool', name='read', args=H83.location(p)) for p, _ in H83.folded_passages()]
        return reads + [ASK] + ([] if name == 'hidden' else [DRAFT])
    if group == 'R07' or name in ('callAt', 'callAfter'):
        return []
    if name == 'callBefore':
        return [dict(kind='ask', text='保留什么？')]
    if name == 'sleep':
        return []
    if group in ('R04', 'R10') or name in ('totalAt', 'totalAfter', 'activeAt', 'activeAfter', 'gap'):
        return [SEARCH, ASK]
    return [SEARCH, ASK, DRAFT]


def expected_now(group, name):
    if name in DURATIONS:
        delay = 2200 if group == 'R02' else 7_200_000 if name.startswith('active') else 0
        return 1000 + DURATIONS[name] + delay
    if group == 'R08':
        return 1000 + 7_200_000
    if group == 'R09':
        return 3000
    if group in ('R10', 'R11'):
        return 1000 + 30_000
    return 1000


def check_actions(row):
    name = row['case']
    paths = {
        'correctedReport': 'start correct',
        'edit': 'start saveChapter',
        'stop': 'start stop',
        'revoke': 'start revoke',
        'observer': 'rebuildMemory start revoke start',
        'reject': 'rebuildMemory start register register* rejectProposal rejectProposal*',
        'undo': ('rebuildMemory start register register* acceptProposal acceptProposal* '
                 'restoreVersion restoreVersion*'),
        'downstream': ('rebuildMemory addCondition verifyDependencies verifyDependencies '
                       'start register register* acceptProposal acceptProposal* rebuildMemory '
                       'restoreVersion restoreVersion*'),
    }
    path = paths.get(name, 'start').split()
    actions = row['actions']
    same([a['op'] + ('*' if a.get('reused') else '') for a in actions], path, 'author actions')
    revision = 0
    requests, starts = {}, {}
    proposal = None
    for a in actions:
        op, request = a['op'], a['request']
        assert isinstance(request, str) and request
        replay = request in requests
        assert a.get('reused', False) is replay
        if replay:
            same(a, dict(requests[request], reused=True, revision=revision), 'author receipt')
            continue
        requests[request] = a
        if op in ('start', 'correct'):
            assert a['session'] == request and request not in starts
            assert a['root'] == (request if op == 'start' else 'g')
            starts[request] = revision
        elif op in ('stop', 'revoke'):
            assert a['root'] == 'g'
        else:
            revision += 1
            if op == 'register':
                proposal = f'proposal-{revision}'
                check_fields(a, proposal=proposal, round=1, root='new', draftSession='new')
            if op in ('acceptProposal', 'rejectProposal'):
                same(a['proposal'], proposal, 'proposal identity')
        same(a['revision'], revision, 'business revision')
    same(list(starts), [s['session'] for s in row['sessions']], 'session creation order')
    return starts, proposal


def expected_draft(book, session, revision, proposal, name):
    d = book.result
    assert d and book.phase == 'done'
    status = None if not proposal else 'rejected' if name == 'reject' else 'accepted'
    return dict(root=session['root'], session=session['session'], revision=revision,
                attempt=len(book.frames), selection=H83.SELECTION, fragment=d['text'],
                full=digest(H83.body(d['text'])), permission=1, target=1,
                sources=list(book.sources.values()),
                cited=[dict(book.sources[ref], ref=ref) for ref in d['refs']],
                reports=[], valid=status != 'accepted', proposal=proposal, status=status)


def check_clock(row, s):
    """Reconstruct injected times, including the two active intervals in R03."""
    group, name = row['id'], row['case']
    now = row['now']
    check_fields(s, asOf=None if name == 'unavailable' else now)
    at = now if s['session'] == 'memory' else 1000
    same(s['events'][0]['data']['start'], at, 'goal epoch')
    closed = None
    if s['session'] == 'g':
        if name in ('stop', 'revoke', 'observer'):
            closed = now
        elif name == 'correctedReport':
            closed = 2000
    same(s['closedAt'], closed, 'author closure')
    for e in s['events']:
        if s['session'] == 'fix':
            at = 2000 if e['kind'] == 'start' else now
        elif e['kind'] == 'reply':
            at = 1000 + 120_000 + 7_200_000 if name.startswith('active') else now
        elif e['kind'] in ('late', 'settle') and (name.startswith('call') or name == 'late'):
            at = now
        elif e['kind'] == 'reserve':
            if group == 'R02' and e['data']['action'] == 2:
                at += 2200
            if name.startswith('active'):
                at = {1: 1000, 2: 121_000, 3: now}[e['data']['action']]
        same(e['at'], at, 'time of ' + e['kind'])


def check_ownership(row, s):
    name, group = row['case'], row['id']
    blocked = None
    if name in ('callAt', 'callAfter') or group == 'R07':
        blocked = 'unknown'
    elif group == 'R04' or name in ('totalAt', 'totalAfter', 'activeAt', 'activeAfter'):
        blocked = 'expired'
    elif (name in ('hidden', 'downstream', 'undo') or
          group in ('R09', 'R10') and s['session'] == 'g'):
        blocked = 'draft_conflict'
    same(s.get('blocked'), blocked, 'continuation eligibility')
    # The archived snapshot for gap is from before the injected deletion.
    recovered = (not blocked and name not in ('gap', 'callBefore')) or group == 'R11'
    generation = 2 if name == 'replay' else int(recovered)
    owner = generation > 0 and group != 'R11' or name in ('gap', 'callBefore')
    check_fields(s, owner=owner, generation=generation, rebuild=False, private=bool(s['refs']))
    same(s.get('beforeDamage', False), name == 'gap', 'pre-damage snapshot')


def check_claims(row, kinds):
    name = row['case']
    requests = {
        'concurrent': 'first', 'staleToken': 'resume', 'replay': 'resume', 'conflict': 'resume',
        'fold': 'req-7', 'unrelated': 'req-7', 'activeBefore': 'req-4',
        'correctedReport': 'req-7', 'observer': 'req-8', 'foreign': 'req-5',
        'reject': 'req-4', 'undo': 'req-4', 'downstream': 'req-7',
    }
    expected = []
    for s, key in zip(row['sessions'], kinds):
        if not s['generation']:
            continue
        # Stop at the actual claim boundary. In particular, the reply can
        # either already be durable or still outstanding when we reopen.
        cursor = {'fold': 19, 'unrelated': 19, 'activeBefore': 8,
                  'correctedReport': 1, 'observer': 4}.get(name, 7)
        prefix = Ledger(key)
        for event in s['events'][:cursor]:
            prefix.apply(event)
        count = sum(p['end'] - p['start'] for p in prefix.sources.values())
        claim = dict(session=s['session'], request=requests.get(name, 'req-3'),
                     phase=prefix.phase, cursor=cursor, rebuilt=name == 'snapshot',
                     verifiedUnits=count, verifiedFrames=len(prefix.frames), replayed=False)
        expected.append(claim)
        if name == 'replay':
            expected.extend((dict(claim, replayed=True), dict(claim, replayed=True),
                             dict(claim, request='req-4')))
    same(row['claims'], expected, 'recovery effects and replays')


def check_case(row):
    H83.fields(row, 'id case sample outcome now automatic calls sessions drafts actions claims')
    group, name = row['id'], row['case']
    same(row['outcome'], expected_outcome(group, name), 'case outcome')
    check_fields(row, now=expected_now(group, name), automatic=0)
    kinds = profiles(group, name)
    assert len(kinds) == len(row['sessions'])
    starts, proposal = check_actions(row)
    drafts, ledgers = [], {}
    calls = 0
    for s, key in zip(row['sessions'], kinds):
        book = Ledger(key)
        template = book.task
        check_clock(row, s)
        check_ownership(row, s)
        assert all(e['kind'] != 'release' for e in s['events'])
        if key == 'correctDraft':
            book.inherited_active = ledgers['g'].totals(row['sessions'][0]['closedAt'])['activeMs']
        check_fields(s, **{k: template[k] for k in (
            'root', 'session', 'target', 'permission', 'observer', 'grants', 'instruction')})
        same(s['parent'], 'g' if key == 'correctDraft' else None, 'parent')
        for event in s['events']:
            book.apply(event)
            if event['kind'] == 'reply':
                answer = '只写当时的信封。' if key == 'downstream' else BOOK['correction']
                same(event['data']['author'], answer, 'reply')
            if event['kind'] == 'sent' and book.hold['view'] is not None:
                calls += 1
        same(book.decisions, interactions(group, name, key), 'decision path')
        same(s['frames'], book.frames, 'settled frames')
        book.check_snapshot(s)
        late = name in ('callAt', 'callAfter', 'late')
        check_fields(s, ranges=book.ranges, linked=book.cursor - int(late))
        if book.phase == 'done':
            drafts.append(expected_draft(book, s, starts[s['session']], proposal, name))
        ledgers[s['session']] = book
    same(row['drafts'], drafts, 'manuscripts')
    same(row['calls'], calls, 'independent actor calls')
    check_claims(row, kinds)
    for s in row['sessions']:
        # A correction creates another session but cannot reset the same goal.
        totals = Counter()
        for other in row['sessions']:
            if other['root'] == s['root']:
                through = other['closedAt'] if other['closedAt'] is not None else s['asOf']
                totals.update(ledgers[other['session']].totals(through))
        totals['feeLeft'] = LIMIT['fee'] - totals['paid'] - totals['reserved'] - totals['unknownCost']
        assert totals['feeLeft'] >= 0 and totals['requests'] <= LIMIT['goal']
        same(s['totals'], totals, 'combined goal totals')
    return ledgers


PROBES = ('closed', 'floor', 'receipt', 'inFlight', 'session',
          'child', 'goal', 'fee', 'overOutput', 'scope')


def probe_result(name):
    """Independently price the short scripted limit probes, wire by wire."""
    if name in ('floor', 'scope'):
        return (dict(case=name, calls=2, blocked='expired') if name == 'floor'
                else dict(case=name, calls=1, blocked='draft_conflict'))
    pack = 6 if name == 'fee' else LIMIT['session']
    target = dict(closed=0, receipt=1, inFlight=1, overOutput=1,
                  child=LIMIT['session'], session=LIMIT['session']).get(name, LIMIT['goal'])
    paid = requests = unknown = calls = 0
    for i in range(target):
        if i % pack == 0:
            session = dict(OLD['first']['sessions'][0])
            if name == 'child':
                session['grants'] = ['delegate', 'edit', 'read']
            if i:
                # A new correction withdraws the previous rights and starts
                # a new session under the remaining shared allowance.
                session.update(grants=[], target=i // pack + 1, instruction='仅核实，缺证追问。',
                               scope=H83.EMPTY_SCOPE)
            catalog = [H83.location(pin) for pin, _ in passage_set('first')]
            task = H83.make_task(session, catalog, False)
            history = []
            count = min(LIMIT['session'], LIMIT['goal'] - i)
        tail = dict(tools=LIMIT['tools'] - int(name == 'child' and i > 0),
                    decisions=count - i % pack, readUnitsPerQuery=4096, time=LIMIT['perCallMs'])
        schedule = name == 'child' and i == 0
        outer = H83.wire_units(task, history, tail, False)
        inner = 0 if schedule else H83.wire_units(dict(task, scope=session['scope']), history,
                                                 tail, False)
        assert max(inner, outer) <= LIMIT['primary']
        costs = dict(units=outer, inner=inner)
        reserve = rate(costs, LIMIT['singleOutput'])
        if paid + reserve > LIMIT['fee']:
            assert name == 'fee'
            break
        requests += 1
        calls += int(not schedule)
        if name in ('inFlight', 'overOutput'):
            unknown = reserve
            break
        if schedule:
            decision = CONTROL[1]
            history.append(dict(decision=decision, observation=dict(run='r1')))
        else:
            question = {'receipt': '何时？', 'fee': '雨' * 1200, 'goal': '请补充。'}.get(name, ASK['text'])
            decision = dict(kind='ask', text=question)
            reply = BOOK['correction'] if i < pack else '只写当时的信封。'
            history.extend([dict(decision=decision), dict(author=reply)])
        paid += rate(costs, units(encode(decision)))
    assert (requests < target) == (name == 'fee')
    return dict(case=name, calls=calls, requests=requests, paid=paid, reserved=0,
                unknownCost=unknown, feeLeft=LIMIT['fee'] - paid - unknown,
                activeMs=LIMIT['activeMs'] if name == 'closed' else 0, waitMs=0)


def check_probe(row):
    same(row, probe_result(row['case']), 'limit probe')


def matrix(cases, crashes, limits):
    rounds = range(PLAN['samples'])
    same(len(cases), len(CASES) * len(rounds), 'functional row count')
    same(len(crashes), len(POINTS) * len(rounds) + len(PLAN['special']), 'crash row count')
    same([r['case'] for r in limits], PROBES, 'limit matrix')
    same([[r['sample'], r['id'], r['case']] for r in cases],
         [[n, group, name] for n in rounds for group, name in CASES], 'functional matrix')
    same([[r['sample'], r['point']] for r in crashes],
         [[n, point] for n in rounds for point in POINTS] + [[0, p] for p in PLAN['special']],
         'interruption matrix')


def comparable(book):
    # Exclude clock readings and the reserve/release pair for an unsent
    # request. All actual attempts, the bill and original pins remain.
    frames = [{k: v for k, v in f.items() if k not in ('at', 'until')} for f in book.frames]
    budget = {k: v for k, v in book.budget().items() if k not in ('activeMs', 'waitMs')}
    return dict(frames=frames, budget=budget, decisions=book.decisions,
                sources=book.sources, consumed=book.consumed, reports=book.reports)


def verify(cases, crashes, limits, detail=False):
    matrix(cases, crashes, limits)
    for probe in limits:
        check_probe(probe)
    baseline, results, interruptions = {}, Counter(), Counter()
    for row in cases + crashes:
        point = row.get('point')
        key = point or row['case']
        try:
            stable = {k: v for k, v in row.items() if k not in ('reopenUs', 'sample')}
            if point:
                book = crash(row)
                if point == PLAN['control']:
                    control = comparable(book)
                if point in PLAN['points']:
                    interruptions[row['result']] += 1
                if point not in PLAN['unknown']:
                    same(comparable(book), control, 'interrupted vs uninterrupted execution')
                summary = [row['result'], row['final']['attempts'], 'decisions',
                           book.paid, 'paid', book.budget()['unknownCost'], 'unknown']
            else:
                all_books = check_case(row).values()
                statuses = ['unknown' if b.sent else b.phase for b in all_books]
                results.update(statuses)
                summary = [','.join(statuses), row['calls'], 'calls',
                           sum(b.paid for b in all_books), 'paid']
            if key not in PLAN['special']:
                assert baseline.setdefault(key, encode(stable)) == encode(stable), 'inconsistent repeat'
            if detail and not row['sample']:
                print(key, *summary)
        except (AssertionError, KeyError, IndexError, TypeError, ValueError,
                AttributeError, StopIteration) as error:
            raise AssertionError((key, row['sample'], str(error))) from error
    print('PASS', len(CASES), 'functional cases x', PLAN['samples'], 'sessions', dict(results))
    print('PASS', len(PLAN['points']), 'kill points x', PLAN['samples'],
          dict(interruptions), '+', PLAN['samples'], 'controls, realWait, lock')
    print('PASS', len(limits), 'boundary probes')
    if detail:
        claims = [c for row in cases for c in row['claims'] if not c['replayed']]
        print('functional recoveries/frames/UTF-16', len(claims),
              sum(c['verifiedFrames'] for c in claims), sum(c['verifiedUnits'] for c in claims))
        kills = [row for row in crashes if row['point'] in PLAN['points']]
        recovered = [row['receipts'] for row in kills if row['receipts']['restore']]
        print('post-kill recoveries/frames/UTF-16', len(recovered),
              sum(c['verifiedFrames'] for c in recovered),
              sum(c['verifiedUnits'] for c in recovered))
        for label, sample in [('first', [r for r in kills if not r['sample']]),
                              ('warm', [r for r in kills if r['sample']]), ('all', kills)]:
            times = sorted(row['reopenUs'] for row in sample)
            p95 = times[(95 * len(times) - 1) // 100]
            print(label, len(times), 'reopen us median/p95/max', median(times), p95, times[-1])


if __name__ == '__main__':
    args = options()
    verify(H83.read(args.cases), H83.read(args.crash), H83.read(args.limits), args.detail)
