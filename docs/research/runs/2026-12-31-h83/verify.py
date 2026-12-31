"""Independent offline checks for the H8.3 synthetic author transactions."""
import argparse
import hashlib
import json
from collections import Counter
from pathlib import Path

if not __debug__:
    raise RuntimeError('This verifier requires Python assertions')

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
ARCHIVES = (
    'h71 h72 h73 h74 h75 h7-fixed-01 h7-fixed-01-results '
    'h7-free-01 h7-free-01-results h7-free-02 h7-free-02-results '
    'cache-free-02 cache-free-02-results h81 h82'
).split()


def encode(data):
    return json.dumps(data, sort_keys=True, separators=(',', ':'), ensure_ascii=False, allow_nan=False)


def digest(data):
    return hashlib.sha256(encode(data).encode()).hexdigest()


def unique_fields(pairs):
    record = dict(pairs)
    assert len(record) == len(pairs), 'duplicate JSON field'
    return record


def fields(record, names, integers=''):
    assert set(record) == set(names.split()), (names, sorted(record))
    assert all(type(record[name]) is int for name in integers.split())


def read(path):
    return [json.loads(line, object_pairs_hook=unique_fields)
            for line in path.read_text(encoding='utf-8').splitlines()]


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def archive(name):
    return HERE.parent / ('2026-12-31-' + name)


def check_archives():
    # Pin the original manifests before following any of their source paths.
    data = b''.join((archive(name) / 'SHA256SUMS').read_bytes() for name in ARCHIVES)
    assert hashlib.sha256(data).hexdigest() == 'b0bc5f510b4071aebdb57107bfca6590b43e84173afc0c3e8e5f4f11b3257f43'
    lines = data.decode().splitlines()
    assert len(lines) == 147
    for line in lines:
        fingerprint, name = line.split(None, 1)
        assert sha(ROOT / name) == fingerprint, name
    for run, count in [('fixed-01', 18), ('free-01', 30), ('free-02', 33)]:
        request = archive('h7-' + run) / (run.split('-')[0] + '.json')
        sources = json.loads(request.read_text(encoding='utf-8'))['sources']
        assert len(sources) == count
        for name, expected in sources.items():
            assert sha(ROOT / name) == expected, name


assert sha(HERE / 'cases.json') == '7c53f02345a976c3ec382f1a205a661768324b10c9a5568c69a40e63c8b40c91'
PLAN = json.loads((HERE / 'cases.json').read_text(encoding='utf-8'))
LIMITS = PLAN['limits']
CASES = [(code, scenario) for code, names in PLAN['cases'].items() for scenario in names]
assert len(CASES) == len(set(s for _, s in CASES)) == 32 and PLAN['samples'] == 3
TIMELINES = {'none', 'before', 'after'}
S8_PATH = ROOT / 'tool/s8/case.json'
assert sha(S8_PATH) == 'a1019df58150fd89fcb08dd7e0d074f8e1ffc82e9ea0120ee9d200b631881f36'
S8 = json.loads(S8_PATH.read_text(encoding='utf-8'))
PRIOR = {r['id']: r for r in read(archive('h75') / 'ferry.jsonl')}


def units(text):
    return len(text.encode('utf-16-le')) // 2


def slice16(text, start, end=None):
    raw = text.encode('utf-16-le')
    return raw[2 * start:None if end is None else 2 * end].decode('utf-16-le')


START, END = PLAN['selection']
ORIGINAL = PLAN['original']
SELECTION = dict(chapter='c101', version='v101', start=START, end=END,
                 text=slice16(ORIGINAL, START, END))


def body(fragment):
    return slice16(ORIGINAL, 0, START) + fragment + slice16(ORIGINAL, END)


def chronology(case, outcome):
    # These three independent controls preserve the S8 text and event offsets.
    text, testimony = S8['chapters'][2], S8['edits']['witness']
    if case == 'before':
        text = testimony + text
    elif case == 'after':
        text += testimony
    pos = units(text[:text.index('转告阿岚')])
    anchor = units(text[:text.index(testimony)]) if testimony in text else None
    known = anchor is not None and anchor + units(testimony) <= pos
    expected = dict(id=case, result='blocked', calls=4, reviews=PLAN['reviews'][case],
                    retelling=pos, knowledge=[3] if known else [], reextracted=[2],
                    summaryStale=True, restored=True, reviewRequired=True)
    if anchor is not None:
        expected['witness'] = anchor
    assert encode(outcome) == encode(expected) == encode(PRIOR[case])


def prose(n, version, text, start=0, end=None):
    if end is None:
        end = units(text)
    return dict(chapter=n, id=f'c{n}', version=version, start=start, end=end,
                source='prose', digest=digest(slice16(text, start, end)))


def folded_passages():
    pins = []
    for n in range(2, 7):
        message = PLAN['first'] if n == 2 else f'陈默是第{n}幅画的同名人物。'
        text = ('潮' * 256 + message).ljust(900, '雨')
        pins.append((prose(n, f'v{n}', text, 192, 639), slice16(text, 192, 639)))
    return pins


# Rebuild both local generation envelopes. Only the system prompt literals
# come from the pinned Dart file. No Dart code or network is executed here.
TEMPLATE = json.loads((archive('h72') / 'template.json').read_text(encoding='utf-8'))
PROMPTS = (ROOT / 'agent/lib/src/openai_decision.dart').read_text(encoding='utf-8')
EMPTY_SCOPE = dict(kind='none', first=0, last=0, until=0)


def prompt(name):
    parts = PROMPTS.split('const ' + name + ' =', 1)[1].split(';', 1)[0].split("'")
    return ''.join(parts[1::2])


def obj(fields):
    return dict(type='object', properties=fields, required=list(fields), additionalProperties=False)


def schema(task, child):
    # Mirror the allowed choice set from rights. Changes to nested required
    # fields change the measured wire even when the event stream is unchanged.
    text = dict(type='string')
    refs = dict(type='array', items=text)
    team = 'collaboration' in task
    actions = {}

    def action(name, **fields):
        actions[name] = obj({name: obj(fields)})

    output = dict(text=text, refs=refs)
    if team:
        use = obj(dict(run=text, adopt=dict(type='boolean'), reason=text))
        output['uses'] = dict(type='array', items=use)
    action('answer', **output)
    if task['canEdit']:
        action('replace', **output)
    for name in ('ask', 'wait', 'stop'):
        action(name, text=text)
    if child:
        action('report', text=text, refs=refs, counterRefs=refs, gaps=refs)
    for tool in task['tools']:
        action('tool_' + tool['name'], **{k: dict(type=t) for k, t in tool['args'].items()})
    if team:
        action('delegate_spawn', key=text, mode=dict(type='string', enum=['fresh', 'scoped']),
               question=text, purpose=text, deliverable=dict(type='string', enum=['observation']),
               until=dict(type='integer'), stop=text, refs=refs)
        for name in ('wait', 'cancel', 'send', 'followup'):
            more = {'send': {'ref': text}, 'followup': {'question': text}}.get(name, {})
            action('delegate_' + name, key=text, run=text, **more)
    return obj(dict(decision=dict(anyOf=list(actions.values()))))


def wire_units(task, history, tail, child):
    extra = prompt('readerPrompt') if child else prompt('teamPrompt') if 'collaboration' in task else ''
    system = TEMPLATE['input'][0]['content'] + extra
    messages = [dict(role='system', content=system)]

    def user(mark, **data):
        content = encode(data)
        if not child and mark:
            content = [dict(type='input_text', text=content,
                            prompt_cache_breakpoint=dict(mode='explicit'))]
        messages.append(dict(role='user', content=content))

    user(True, task=task)
    count = 0
    for i, event in enumerate(history):
        closed = 'decision' in event and 'observation' in event
        count += int(closed)
        user(closed and count in (1, 3, 7), event=i, data=event)
    user(False, remaining=tail)
    fmt = dict(TEMPLATE['text']['format'], schema=schema(task, child))
    wire = dict(TEMPLATE, input=messages, text=dict(format=fmt), prompt_cache_options=dict(mode='explicit'))
    return units(encode(wire))


def tool(name):
    args = (dict(chapter='integer', version='string', start='integer', end='integer')
            if name == 'read' else dict(query='string'))
    return dict(name=name, effect='localRead', args=args)


def make_task(session, catalog, child):
    grants = [] if child else session['grants']
    tools = []
    task = dict(goal='独立阅读选段，报告直观感受。' if child else session['instruction'],
                target=session['target'], permission=session['permission'], policy='h7-offline',
                canEdit='edit' in grants, selection=SELECTION, until=PLAN['chapter'], tools=tools)
    if not child and session['observer'] is not None:
        task['observer'] = session['observer']
    if 'read' in grants:
        tools.extend([tool('read'), tool('search')])
        task['catalog'] = catalog
    if 'memory' in grants:
        tools.append(tool('knowledge'))
    if 'delegate' in grants:
        task['collaboration'] = dict(modes=['fresh', 'scoped'], operations=['spawn', 'wait', 'cancel'])
    return task


def location(pin):
    return {k: pin[k] for k in ('chapter', 'version', 'start', 'end')}


def observation(decision, passages, attempt):
    name, args = decision['name'], decision['args']
    scanned, hits = [], []
    for pin, text in passages:
        if name == 'read' and location(pin) != args:
            continue
        assert pin['digest'] == digest(text)
        assert (name == 'knowledge') == (pin['source'] == 'fact')
        match = name == 'read' or args['query'] in text
        entry = {k: v for k, v in pin.items() if k not in ('id', 'digest')}
        size = units(text)
        assert size == pin['end'] - pin['start']
        scanned.append(dict(entry, returned=size if match else 0, units=size, digest=digest(text)))
        if match:
            hits.append(dict(entry, quote=text, ref=f'lead/e{attempt}-{len(hits)+1}'))
    assert sum(s['units'] for s in scanned) <= 4096
    assert name != 'read' or len(hits) == 1
    result = dict(scanned=scanned, matches=hits, truncated=False)
    if not hits:
        result['gap'] = '仅覆盖已读范围，未读到不能证明不存在'
    return result


def project(task, history, tail, child, cap):
    # A04 has five distinct reads. Preserve the first and last three.
    # Only event 2 can exit and only on physically crossing the threshold.
    size = wire_units(task, history, tail, child)
    projected, ranges = history, []
    if cap == LIMITS['fold'] and len(history) == 5 and size * 5 >= cap * 4:
        pin = history[1]['observation']['matches'][0]
        fields = [pin[k] for k in ('chapter', 'version', 'start', 'end', 'source')]
        nav = dict(rule='evidence-2', first=2, last=2, entries=[['read', 1, *fields]])
        projected = [history[0], dict(navigationOnly=nav), *history[2:]]
        ranges = [[2, 2]]
        folded = wire_units(task, projected, tail, child)
        assert folded < size
        size = folded
    visible = [h['ref'] for e in projected for h in e.get('observation', {}).get('matches', [])]
    normalized = dict(task, history=projected, remaining=dict(tail, time=0))
    return size, ranges, visible, digest(normalized)


def verify_frames(session, passages, cap, folds):
    # Recreate the actual history in this session. Names like lead/e1-1
    # may recur in another session and must never resolve across sessions.
    fields(session, 'root session parent target permission grants observer instruction scope frames extra',
           'target permission extra')
    fields(session['scope'], 'kind first last until', 'first last until')
    frames = session['frames']
    assert len(frames) <= LIMITS['session'] and session['extra'] == LIMITS['extraReads']
    catalog = [location(p) for p, _ in passages if p['source'] == 'prose']
    history, references, jobs, replies, consumed = [], {}, [], {}, []
    tools, deadline = LIMITS['tools'], LIMITS['deadlineMs']
    materialized = 0
    for i, f in enumerate(frames, 1):
        run, kind = f['run'], f['kind']
        fields(f, 'run attempt kind units outer originalUnits hydratedUnits msLeft view visible ranges refs '
               + ('reason' if kind == 'blocked' else 'decision'),
               'attempt units outer originalUnits hydratedUnits msLeft')
        child = run != 'lead'
        assert f['attempt'] == i and (not child or run in jobs)
        assert 0 < f['msLeft'] <= deadline
        deadline = f['msLeft']
        tail = dict(decisions=LIMITS['session'] + 1 - i, tools=tools,
                    readUnitsPerQuery=4096, time=deadline)
        prefix = [] if child else history
        # The outer H7 view replays all earlier hits even when the inner
        # actor only sees navigation. A fresh child receives none of them.
        total = sum(units(hit['quote']) for event in prefix
                    for hit in event['observation'].get('matches', []))
        previous = 0 if child else materialized
        assert f['originalUnits'] == total - previous
        assert f['hydratedUnits'] == previous
        if not child:
            materialized = total
        outer = make_task(session, catalog, child)
        assert f['outer'] == wire_units(outer, prefix, tail, child) <= LIMITS['primary']
        if kind == 'delegate':
            assert not child and 'collaboration' in outer
            expected = 0, [], [], None
        else:
            inner = dict(outer, scope=EMPTY_SCOPE if child else session['scope'])
            expected = project(inner, prefix, tail, child, cap)
            assert expected[0] <= cap
            if expected[1]:
                folds[wire_units(inner, prefix, tail, child), expected[0]] += 1
        assert encode([f['units'], f['ranges'], f['visible'], f['view']]) == encode(expected), (
            session['session'], i)
        assert set(f['refs']) <= set(f['visible'])
        if kind == 'blocked':
            assert i == len(frames) and not f['refs'] and f['reason'] == 'staleProjection'
            break
        d = f['decision']
        assert d['kind'] == kind and f['refs'] == d.get('refs', [])
        if child:
            assert run not in replies
            text = {'r1': '保留姓名，只写听说。', 'r2': '删去姓名，保留犹豫。'}[run]
            assert d == dict(kind='report', text=text, refs=[], counterRefs=[], gaps=[])
            replies[run] = d
        elif kind in ('tool', 'delegate'):
            tools -= 1
            assert tools >= 0
            if kind == 'tool':
                fields(d, 'kind name args')
                assert d['name'] in [t['name'] for t in outer['tools']]
                seen = observation(d, passages, i)
                for hit in seen['matches']:
                    pin = next(p for p, _ in passages if location(p) == location(hit))
                    references[hit['ref']] = pin
            elif d['name'] == 'spawn':
                assert d['args'] == dict(key=f'k{len(jobs)+1}', mode='fresh',
                                         question='哪一处动静最易泄露身份？', purpose='决定是否保留节奏',
                                         deliverable='observation', until=PLAN['chapter'],
                                         stop='找到直接依据或说明缺口', refs=[], preset=None)
                jobs.append(f'r{len(jobs)+1}')
                seen = dict(run=jobs[-1])
            else:
                key = d['args']['run']
                assert d['name'] == 'wait' and key in replies and key not in consumed
                assert d['args'] == dict(key='wait-' + key, run=key)
                consumed.append(key)
                seen = dict(run=key, report=replies[key])
            history.append(dict(decision=d, observation=seen))
        else:
            assert i == len(frames) and kind in ('ask', 'answer', 'replace')
            if kind == 'replace':
                fields(d, 'kind text refs' + (' uses' if consumed else ''))
                assert 'edit' in session['grants'] and f['refs']
                assert [u['run'] for u in d.get('uses', [])] == consumed
    return references, replies


def check_draft(draft, session, sources, reports):
    fields(draft, 'root session target permission attempt selection fragment full sources cited '
           'reports revision valid proposal status', 'target permission attempt revision')
    end = session['frames'][-1]
    assert end['kind'] == 'replace' and end['run'] == 'lead'
    decision = end['decision']
    assert draft['attempt'] == end['attempt']
    for k in ('root', 'session', 'target', 'permission'):
        assert draft[k] == session[k]
    assert encode(draft['selection']) == encode(SELECTION)
    assert draft['fragment'] == decision['text']
    assert draft['full'] == digest(body(draft['fragment']))
    assert encode(draft['sources']) == encode(list(sources.values()))
    assert encode(draft['cited']) == encode([dict(sources[ref], ref=ref) for ref in decision['refs']])
    assert draft['reports'] == [
        dict(run=u['run'], text=reports[u['run']]['text'], sources=[], use=u)
        for u in decision.get('uses', [])
    ]
    assert type(draft['valid']) is bool


def downstream():
    return dict(coverage=[102, 100, 102, 102], reviews=[102], afterUndo=[102],
                reextracted=[101], condition=['met', 'missing', 'met'], status='review_required',
                next=digest('阿岚见林舟欲言，放下船桨。'), accepted=digest(body(PLAN['C'])),
                final=digest(ORIGINAL))


# '*' means successful replay of an earlier request. Check the order even
# when removing or adding a replay would leave all business revisions intact.
EDIT = ('rebuildMemory ' + 'verifyDependencies ' * PLAN['chapter']
        + 'start add register saveChapter revoke rejectProposal rebuildMemory')
RENEW = EDIT + ' start revoke start'
PATHS = {
    'first': 'start',
    'add': 'start add',
    'cancel': 'start add cancel register',
    'retry': 'start add retry register',
    'correctDraft': 'start add correct',
    'correctPending': 'start add register correct register* rejectProposal',
    'reselect': 'start add register reselect register register* rejectProposal',
    'foldDeliver': 'start',
    'foldRegister': 'start',
    'foldAccept': 'start register',
    'foldRestore': 'start register saveChapter restoreVersion',
    'edit': EDIT,
    'memory': 'rebuildMemory start',
    'privateNoise': 'rebuildMemory start',
    'revoke': 'start register add revoke revoke*',
    'stop': 'start register add stop stop*',
    'wrongReplay': 'start register add revoke revoke*',
    'early': EDIT + ' resolveImpact start revoke start',
    'lateGap': RENEW,
    'lateLimited': RENEW,
    'opposite': 'start',
    'lateReply': 'start correct correct*',
    'oneRound': 'start add register register*',
    'correctionFirst': 'start register correct register* correct* rejectProposal',
    'acceptFirst': 'start register acceptProposal revoke register* revoke* acceptProposal*',
    'revokeFirst': 'start register revoke register* revoke* rejectProposal',
    'reject': RENEW + ' register register* rejectProposal rejectProposal*',
    'restore': RENEW + ' register register* acceptProposal acceptProposal* restoreVersion',
    'downstream': ('rebuildMemory addCondition verifyDependencies verifyDependencies '
                   'start register acceptProposal rebuildMemory restoreVersion'),
}


AUTHOR_FIELDS = {
    'start': 'root session', 'add': 'root session priorSession',
    'retry': 'root session priorSession', 'correct': 'root session',
    'register': 'root draftSession proposal round', 'cancel': 'root priorSession',
    'reselect': 'root', 'revoke': 'root', 'stop': 'root',
    'acceptProposal': 'proposal', 'rejectProposal': 'proposal',
}


def replay_actions(row):
    """Replay controls separately from business revisions and from source changes."""
    case = row['case']
    assert [a['op'] + ('*' if a.get('reused') else '') for a in row['actions']] == PATHS[case].split()
    sessions = {s['session']: s for s in row['sessions']}
    drafts = {d['session']: d for d in row['drafts']}
    assert len(sessions) == len(row['sessions']) and len(drafts) == len(row['drafts'])
    assert drafts.keys() == {key for key, s in sessions.items()
                             if s['frames'] and s['frames'][-1]['kind'] == 'replace'}
    seen, starts, roots, rounds, pending = {}, {}, {}, {}, {}
    invalid, registered, occupied = set(), set(), set()
    proposals = {sid: (None, None) for sid in drafts}
    revision = last_request = 0

    def clear_root(root_id):
        invalid.update(sid for sid in starts if sessions[sid]['root'] == root_id)

    for a in row['actions']:
        op, rid, root = a['op'], a['request'], a.get('root')
        extra = ' reused ' + AUTHOR_FIELDS[op] if op in AUTHOR_FIELDS else ''
        fields(a, 'op request revision' + extra, 'revision round' if op == 'register' else 'revision')
        assert isinstance(rid, str) and rid
        identity = {k: v for k, v in a.items() if k not in ('revision', 'reused')}
        assert a.get('reused', False) is (rid in seen)
        if rid in seen:
            assert identity == seen[rid] and a['revision'] == revision
            continue
        seen[rid] = identity
        if rid.startswith('req-'):
            # Denials leave gaps in the request sequence, but never write.
            assert int(rid[4:]) > last_request
            last_request = int(rid[4:])
        elif op == 'cancel':
            assert rid == 'branch'
        elif op in ('revoke', 'stop'):
            assert rid == 'close' and row['id'] == 'A07'
        else:
            assert rid == a['session']
        if op in ('start', 'add', 'retry', 'correct'):
            sid = a['session']
            s = sessions[sid]
            assert sid == rid and sid not in starts
            assert s['root'] == root and s['permission'] == 1
            assert s['grants'] == sorted(set(s['grants']))
            if op == 'start':
                assert root == rid and root not in roots and s['parent'] is None
                roots[root], rounds[root] = 1, 1
            else:
                parent = s['parent']
                assert parent in starts and sessions[parent]['root'] == root
                previous = sessions[parent]
                if op != 'correct':
                    assert parent == a['priorSession']
                assert set(s['grants']) <= set(previous['grants'])
                assert s['observer'] == previous['observer']
                if op == 'correct':
                    clear_root(root)
                    roots[root] += 1
                    assert s['scope'] == EMPTY_SCOPE and not s['grants']
                    assert s['instruction'] == PLAN['correction']
                elif op == 'retry':
                    assert parent == 'b'
                    assert s['instruction'] == previous['instruction']
                    invalid.add(parent)
                else:
                    assert parent == 'g'
                    extra = '先核对来源。' if sid == 'wait' else PLAN['correction']
                    assert s['instruction'] == previous['instruction'] + '\n补充：' + extra
            assert s['target'] == roots[root] > 0
            starts[sid] = revision
        elif op in ('revoke', 'stop', 'reselect', 'cancel'):
            assert roots[root] > 0
            if op in ('revoke', 'stop'):
                assert root == ('memory' if 'memory' in starts else 'g')
                roots[root] = 0
                clear_root(root)
            elif op == 'reselect':
                rounds[root] += 1
                invalid.update(sid for sid in registered if sessions[sid]['root'] == root)
            else:
                sid = a['priorSession']
                assert sid == 'b' and sid in starts and sessions[sid]['root'] == root
                invalid.add(sid)
        else:
            revision += 1
            if op == 'register':
                sid, pid = a['draftSession'], a['proposal']
                assert sid in starts and sid not in invalid and sid not in registered
                assert drafts[sid]['root'] == root and roots[root] == drafts[sid]['target']
                assert a['round'] == rounds[root] and (root, a['round']) not in occupied
                first_b = case in ('correctPending', 'reselect') or PATHS[case].startswith(EDIT)
                assert sid == ('b' if first_b and not registered else root)
                assert pid == f'proposal-{revision}'
                registered.add(sid)
                occupied.add((root, a['round']))
                pending[pid] = sid
                proposals[sid] = (pid, 'pending')
            elif op in ('acceptProposal', 'rejectProposal'):
                pid = a['proposal']
                assert pid in pending
                sid = pending.pop(pid)
                if op == 'acceptProposal':
                    assert sid not in invalid
                    invalid.update(starts)
                proposals[sid] = (pid, 'accepted' if op == 'acceptProposal' else 'rejected')
            else:
                assert op in ('rebuildMemory', 'saveChapter', 'restoreVersion',
                              'verifyDependencies', 'addCondition', 'resolveImpact')
                if op in ('saveChapter', 'restoreVersion', 'rebuildMemory'):
                    invalid.update(starts)
        assert a['revision'] == revision, (op, revision, a)

    # A04 intentionally injects a dispute without incrementing the work
    # revision. The disputed chapter is a dependency although no longer cited.
    if row['case'] in ('foldRegister', 'foldAccept'):
        assert any(p['chapter'] == 3 for p in drafts['g']['sources'])
        invalid.add('g')
    assert list(starts) == list(sessions)
    for sid, draft in drafts.items():
        assert draft['revision'] == starts[sid]
        assert draft['valid'] is (sid not in invalid), (sid, invalid)
        assert (draft['proposal'], draft['status']) == proposals[sid]
    return starts


def fact_text(sealed):
    fact = (dict(subject='信封', property='开合', value='封着', observer='林舟')
            if sealed else
            dict(subject='陈默', property='姓名', value='只听说过名字', observer='林舟'))
    return json.dumps(fact, ensure_ascii=False, separators=(',', ':'))


def passages_for(row, session, revision):
    scope = session['scope']
    if scope == EMPTY_SCOPE:
        return []
    edits = [a['revision'] for a in row['actions']
             if a['op'] == 'saveChapter' and a['revision'] <= revision]
    version = f'version-{edits[-1]}' if edits else 'v2'
    if scope['kind'] == 'memory':
        assert session['observer'] == '林舟' and session['grants'] == ['memory']
        assert scope == dict(kind='memory', first=2, last=100, until=100)
        text = fact_text(edits and row['case'] != 'early')
        key = digest(text)
        pin = dict(chapter=2, version=version + '/' + key, start=0, end=units(text), source='fact',
                   observer='林舟', digest=key)
        return [(pin, text)]
    assert session['observer'] is None
    assert session['grants'] == (['delegate'] if row['id'] == 'A09' else []) + ['edit', 'read']
    if row['case'] == 'lateGap' and session['session'] == 'new':
        assert scope == dict(first=2, last=3, until=100, kind='prose')
        return [(prose(3, 'v3', PLAN['late']), PLAN['late'])]
    folded = row['id'] == 'A04'
    assert scope == dict(first=2, last=6 if folded else 2, until=100, kind='prose')
    if folded:
        return folded_passages()
    source = PLAN['sealed'] if row['case'] == 'downstream' else PLAN['first']
    if edits:
        source = PLAN['first'] + '那时信还封着。' if row['case'] == 'early' else PLAN['sealed']
    return [(prose(2, version, source), source)]


def expect_case(row):
    case = row['case']
    conflict = 'draft_conflict'
    expected = {
        'first': dict(body=digest(ORIGINAL), revision=0),
        'add': dict(valid=['g', 'b']),
        'cancel': dict(blocked=conflict, branch='cancel'),
        'retry': dict(blocked=conflict, branch='retry'),
        'correctDraft': dict(round=1, target=2, blocked=[conflict]*2),
        'correctPending': dict(round=1, target=2, blocked=[conflict]*2),
        'reselect': dict(round=2, target=1, blocked=[conflict]),
        'foldDeliver': dict(blocked=conflict, phase='delivery', changed=3),
        'foldRegister': dict(blocked=conflict, phase='register', changed=3, sameRevision=True),
        'foldAccept': dict(blocked=conflict, phase='accept', changed=3, sameRevision=True),
        'foldRestore': dict(blocked=conflict, phase='accept', changed=3, sameRevision=False),
        'opposite': dict(consumed=['r2', 'r1'], uses=[False, True], independent=2),
        'lateReply': dict(late=conflict, window='staleProjection', consumed=['r1'],
                          unknown=0, target=2, newRefs=[], phase='waiting'),
        'oneRound': dict(winner='g', loser='b', first='version_conflict', refreshed=conflict,
                         registrations=1, revision=1),
        'acceptFirst': dict(control='revoke', denied=conflict, wrongReplay='request_conflict',
                            status='accepted', final=digest(body(PLAN['A'])), revision=2),
        'downstream': downstream(),
    }
    for name, control in [('revokeFirst', 'revoke'), ('correctionFirst', 'correct')]:
        expected[name] = dict(control=control, denied=conflict, afterRestart=conflict,
                              status='rejected', final=digest(ORIGINAL), revision=2)
    for name in ('revoke', 'stop', 'wrongReplay'):
        errors = [conflict] * 4 + (['request_conflict'] if name == 'wrongReplay' else [])
        expected[name] = dict(blocked=errors, state='stop' if name == 'stop' else 'revoke',
                              automatic=0, restoreReplayed=True)
    if case in ('memory', 'privateNoise') or PATHS[case].startswith(EDIT):
        sealed = case not in ('memory', 'privateNoise', 'early')
        memory = dict(kind='waiting', source='fact', fact=digest(fact_text(sealed)),
                      observer='林舟', privateHits=0, prose='denied')
        expected['memory'] = expected['privateNoise'] = memory
    if PATHS[case].startswith(EDIT):
        late = PLAN['late']
        retelling = units(late[:late.index('转告阿岚')])
        witness = units(late[:late.index('船夫')])
        assert witness > retelling
        # One rebuild, one verification per chapter, one registration and one save.
        changes = dict(old=conflict, version=f"version-{PLAN['chapter'] + 3}",
                       summaryStale=True, reextracted=[2], retelling=retelling,
                       witness=witness, early=case == 'early')
        if case == 'early':
            changes['reviewed'] = [2]
        if case != 'edit':
            changes.update(memory=memory, phase='waiting' if case == 'lateGap' else 'done')
        if case in ('reject', 'restore'):
            restored = case == 'restore'
            changes.update(coverage=[101, 100, 101] if restored else [101, 101],
                           final=digest(ORIGINAL), status='accepted' if restored else 'rejected',
                           replayed=True)
            if restored:
                changes['accepted'] = digest(body(PLAN['C']))
                changes['restoreReplayed'] = True
        expected[case] = changes
    assert encode(row['outcome']) == encode(expected[case]), (case, row['outcome'])
    if row['id'] == 'A04':
        final = row['sessions'][0]['frames'][-1]
        assert final['ranges'] == [[2, 2]] and len(final['visible']) == 4
        assert final['kind'] == ('blocked' if case == 'foldDeliver' else 'replace')
    if case == 'opposite':
        assert row['drafts'][0]['reports'] == [
            dict(run='r2', sources=[], text='删去姓名，保留犹豫。',
                 use=dict(run='r2', adopt=False, reason='作者要求保留姓名')),
            dict(run='r1', sources=[], text='保留姓名，只写听说。',
                 use=dict(run='r1', adopt=True, reason='符合听说的证词')),
        ]


def check_script(row):
    """Pin the author branch and allowed wording independently of decision hashes."""
    case = row['case']
    sessions = ['g']
    asks = dict(memory='可见记忆没有说明消息来源，请补充依据。', wait='是否保留姓名？',
                fix='请提供当前授权下的证据。' if case == 'lateReply' else '请指定可查证的范围。')
    if row['id'] == 'A06':
        sessions = ['memory']
    elif case == 'downstream':
        sessions = ['new']
    elif row['id'] == 'A07':
        sessions.append('wait')
    elif 'add' in PATHS[case].split():
        sessions.append('b')
    if case == 'retry':
        sessions.append('branch')
    if 'correct' in PATHS[case].split():
        sessions.append('fix')
    if PATHS[case].startswith(EDIT) and case != 'edit':
        sessions.extend(['memory', 'new'])
    if case == 'lateGap':
        asks['new'] = '缺少转述前的姓名依据，请补充。'
    assert [s['session'] for s in row['sessions']] == sessions

    drafts = []
    allowed = dict(g='B' if case == 'opposite' else 'A',
                   b='B', branch='B', new='earlyC' if case == 'early' else 'C')
    for s in row['sessions']:
        sid, frames = s['session'], s['frames']
        if sid == 'g':
            goal = '核实并保留姓名' if row['id'] == 'A09' else '核实姓名'
            assert s['instruction'] == goal + '，只据授权材料拟稿。'
        elif sid == 'memory':
            assert s['instruction'] == '仅核对林舟知道什么。'
        elif sid == 'new':
            assert s['instruction'] == {
                'early': '如有提前的姓名证词，只写听说。',
                'lateGap': '必须确认转述前已知姓名。',
                'downstream': '按原文只写当时的信封。',
            }.get(case, '只据新正文写当时的信封。')
        if case == 'correctionFirst' and sid == 'fix':
            assert not frames
            continue
        last = frames[-1]
        if sid in asks:
            assert last['decision'] == dict(kind='ask', text=asks[sid])
        elif case in ('foldDeliver', 'lateReply'):
            assert last['kind'] == 'blocked'
        else:
            assert last['kind'] == 'replace' and last['refs'] == ['lead/e1-1']
            drafts.append((sid, PLAN[allowed[sid]]))
        if sid == 'fix':
            assert len(frames) == 1 and s['parent'] == ('b' if 'b' in sessions else 'g')
        elif row['id'] == 'A04':
            assert [f['decision']['args'] for f in frames[:-1]] == [
                location(pin) for pin, _ in folded_passages()
            ]
        else:
            name, query = 'search', '陈默'
            if sid == 'memory':
                name = 'knowledge'
                if case not in ('memory', 'privateNoise', 'early'):
                    query = '信封'
            elif sid == 'new' and case not in ('early', 'lateGap'):
                query = '封着'
            assert frames[0]['decision'] == dict(kind='tool', name=name, args=dict(query=query))
            if row['id'] != 'A09':
                assert len(frames) == 2
            else:
                readers = (['r2', 'lead', 'r1', 'lead', 'lead'] if case == 'opposite'
                           else ['r1', 'lead', 'r2'])
                assert [f['run'] for f in frames] == ['lead'] * 3 + readers
                assert [f['decision']['name'] for f in frames[1:3]] == ['spawn', 'spawn']
                assert [f['decision']['args']['run'] for f in frames[4:-1:2]] == row['outcome']['consumed']
    assert [(d['session'], d['fragment']) for d in row['drafts']] == drafts


def branch(row, folds):
    case = row['case']
    outcome = row['outcome']
    assert type(row['sample']) is int
    if case in TIMELINES:
        assert set(row) == {'case', 'id', 'sample', 'outcome'}
        chronology(case, outcome)
        return
    fields(row, 'case id sample outcome sessions drafts actions')
    expect_case(row)
    check_script(row)
    revisions = replay_actions(row)
    drafts = {d['session']: d for d in row['drafts']}
    calls = Counter()
    cap = LIMITS['fold'] if row['id'] == 'A04' else LIMITS['primary']
    for session in row['sessions']:
        sid = session['session']
        calls[session['root']] += len(session['frames'])
        passages = passages_for(row, session, revisions[sid])
        sources, reports = verify_frames(session, passages, cap, folds)
        if sid in drafts:
            check_draft(drafts[sid], session, sources, reports)
    assert max(calls.values()) <= LIMITS['goal']


def stable(row):
    # Validate lengths at actual remaining time before removing the timer.
    # A change in the number of decimal digits is the *only* permitted delta.
    result = json.loads(encode(row))
    del result['sample']
    for session in result.get('sessions', []):
        for frame in session['frames']:
            extra_digits = len(str(frame.pop('msLeft'))) - 1
            frame['outer'] -= extra_digits
            if frame['units']:
                frame['units'] -= extra_digits
    return result


def verify(rows, detail=False):
    expected = [(group, case, sample) for sample in range(PLAN['samples']) for group, case in CASES]
    assert [(r['id'], r['case'], r['sample']) for r in rows] == expected
    originals, counts, folds = {}, Counter(), Counter()
    for r in rows:
        case = r['case']
        try:
            branch(r, folds)
            normalized = stable(r)
            if case == 'privateNoise':
                assert encode(dict(normalized, case='memory')) == originals['memory']
            stable_row = encode(normalized)
            assert originals.setdefault(case, stable_row) == stable_row, 'inconsistent replay'
        except (AssertionError, KeyError, IndexError, ValueError, StopIteration, TypeError,
                AttributeError) as error:
            raise AssertionError((r['id'], case, r['sample'], str(error))) from error
        frames = [f for s in r.get('sessions', []) for f in s['frames']]
        n = r['outcome']['calls'] if case in TIMELINES else len(frames)
        counts['timeline' if case in TIMELINES else 'format7'] += n
        counts['drafts'] += len(r.get('drafts', []))
        counts['actor'] += sum(f['view'] is not None for f in frames)
        counts['folds'] += sum(bool(f['ranges']) for f in frames)
        for field in ('originalUnits', 'hydratedUnits'):
            counts[field] += sum(f[field] for f in frames)
        if detail and not r['sample']:
            print(r['id'], case, n, 'decisions, drafts',
                  [(d['session'], d['valid'], d['status']) for d in r.get('drafts', [])])
    if detail:
        sessions = [s for r in rows for s in r.get('sessions', [])]
        frames = [f for s in sessions for f in s['frames']]
        for field in ('outer', 'units', 'originalUnits', 'hydratedUnits'):
            values = [f[field] for f in frames if f[field]]
            print(field, 'frames', len(values), 'sum', sum(values), 'peak', max(values))
        print('before and after folding (same scope)', dict(folds))
        for root in ('memory', 'new'):
            values = [f['originalUnits'] for r in rows if r['case'] != 'downstream'
                      for s in r.get('sessions', []) if s['root'] == root and r['id'] != 'A06'
                      for f in s['frames'] if f['originalUnits']]
            print('after edit', root, 'reads', len(values), 'units', sum(values))
    print('PASS', len(PLAN['cases']), 'groups', len(CASES), 'cases x', PLAN['samples'], dict(counts))


def options():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--results', type=Path, default=HERE/'results.jsonl')
    parser.add_argument('--detail', action='store_true')
    return parser.parse_args()


if __name__ == '__main__':
    args = options()
    check_archives()
    verify(read(args.results), args.detail)
