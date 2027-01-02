"""Independent A01–36 oracle for visibility, real continuation and citations."""
from hashlib import sha256
import json
from pathlib import Path


if not __debug__:
    raise RuntimeError('Assertions must be enabled')

CASES = json.loads(Path(__file__).with_name('access.json').read_text(encoding='utf-8'))
PASSAGE = '潮头有一条白船。'
INITIAL = ['ready', 0, 0]
SETTLED = ['reserve', 'sent', 'settle']


def encode(data):
    return json.dumps(data, ensure_ascii=False, separators=(',', ':'))


def passage(spec):
    if spec == 'observer':
        return encode(dict(subject='陈默', property='姓名', value='只听说过名字', observer='林舟'))
    if spec == 'conceal':
        return ''
    if spec == 'units4096':
        return PASSAGE.ljust(4096, '水')
    return PASSAGE


def catalog(entry):
    lengths = {100: len(PASSAGE), 93: len(PASSAGE)}
    if entry == 'conceal':
        lengths = {100: len('禁字'), 96: len('船票编号为青鹭。')}
    if entry in ('units4096', 'units4097'):
        lengths[100] = int(entry[5:])
    return [[i, f'v{i}', 0, lengths.get(i, 2000)]
            for i in range(100, 92, -1) if lengths.get(i, 2000) <= 4096]


def expected(name, sample, fixed):
    plan = CASES[name]
    entry = plan['entry']
    correction = entry.startswith('correct') or entry == 'staleCitation'
    grants = dict(defaultStart=['edit'], correctEmpty=[], observer=['memory'],
                  narrow=['edit']).get(entry, ['edit', 'read'])
    ticket = entry in ('narrow', 'invalidTicket')
    observer = '林舟' if entry == 'observer' else None
    steps, claims, events, refs = [], [], ['start'], []
    row = dict(id=name, sample=sample, entry=entry, target=2 if correction else 1,
               ticket=ticket, grants=grants, observer=observer, steps=steps, claims=claims,
               events=events, refs=refs, revision=int(bool(observer)), automatic=0, cuts=[],
               leak=False, drafts=[], phase='ready')
    if correction and entry != 'correctBeforeSearch':
        row['oldDraft'] = False
    if plan['reopen'] and entry != 'invalidTicket':
        claims.append(INITIAL)
        steps.append('ready')

    if entry == 'invalidTicket':
        steps.append('draft_conflict')
    elif not fixed and 'read' in grants:
        # No actor enters, even when restore has just acquired a valid owner.
        steps.append('visibility')
    elif plan['action'] == 'ask':
        steps.append('waiting')
        if plan['reopen']:
            claims.append(['waiting', 1, 0])
            steps.append('waiting')
        steps.extend(['ready', 'answered'])
        events.extend([*SETTLED, 'reply', *SETTLED])
        row['phase'] = 'answered'
        row['reply'] = '别写成亲见，明确说是听说。' if entry in ('readStart', 'defaultStart') else '只写当时的信封。'
    elif entry in ('ninth', 'units4097', 'staleCitation'):
        steps.append('evidenceGap' if entry == 'staleCitation' else 'format')
        events.extend(['reserve', 'sent', 'invalid'])
        row['phase'] = 'failed'
    else:
        steps.append('ready')
        events.extend(SETTLED)
        text = passage(entry)
        length = len(text.encode('utf-16-le')) // 2
        fingerprint = sha256(encode(text).encode()).hexdigest()
        chapter = 2 if observer else 93 if entry == 'eighth' else 100
        if text:
            refs.append('lead/e1-1')
        if entry == 'edited':
            steps.append('draft_conflict')
            row['revision'] = 1
        else:
            if plan['reopen']:
                steps.append('ready')
                claims.append(['ready', 1, length])
            if observer and not fixed:
                steps.append('invalidCitation')
            else:
                phase = 'waiting' if observer or not text else 'done'
                steps.append(phase)
                row['phase'] = phase
                events.extend(SETTLED)
                row['hits'] = [] if not text else [
                    dict(ref=refs[0], chapter=chapter, start=0, end=length,
                         source='fact' if observer else 'prose', observer=observer,
                         digest=fingerprint)]
                if phase == 'done':
                    row['drafts'].append(dict(valid=True, text='林舟望见一条白船',
                                              cited=[[chapter, f'v{chapter}', fingerprint]]))

    calls = events.count('sent')
    if calls:
        row.update(initialHistory=0, tools=['knowledge'] if observer else
                   ['read', 'search'] if 'read' in grants else [],
                   catalog=catalog(entry) if 'read' in grants else [])
    row.update(calls=calls, attempts=calls, generation=len(claims), linked=len(events),
               cursor=len(events))
    return row


def verify(rows, fixed):
    assert list(CASES) == [f'A{i:02}' for i in range(1, 37)]
    grid = [(name, sample) for sample in range(1, 4) for name in CASES]
    for row, (name, sample) in zip(rows, grid, strict=True):
        prediction = expected(name, sample, fixed)
        assert row.keys() == prediction.keys(), (name, sample, row.keys() ^ prediction.keys())
        for key, value in prediction.items():
            assert json.dumps(row[key], sort_keys=True) == json.dumps(value, sort_keys=True), (name, sample, key, row[key], value)


def extra(rows):
    """An unscored second path through recovery, mixing capabilities."""
    empty = dict(kind='none', first=0, last=0, until=0)
    memory = dict(kind='memory', first=1, last=100, until=100)
    both = dict(kind='prose', first=93, last=100, until=100, memory=memory)
    tests = ['reference', 'memory', 'mixed', 'observer', 'observerTicket', 'narrow']
    for row, kind in zip(rows, tests, strict=True):
        prose = kind == 'mixed'
        fact = kind in ('observer', 'observerTicket')
        read = kind not in ('reference', 'narrow')
        sources = []
        if read:
            sources.append(['fact', 2, '林舟'] if fact else ['memory', 2, None])
        if prose:
            sources.append(['prose', 100, None])
        scope = (both if prose else dict(memory, first=2) if kind == 'observerTicket'
                 else memory if read else empty)
        n = 3 + int(prose)
        trace = ['ready'] * (n - 1 + len(sources)) + ['waiting', 'waiting', 'ready', 'answered']
        assert row == dict(kind=kind, trace=trace, calls=len(sources) + 2, automatic=0,
                           ticket=kind in ('observerTicket', 'narrow'),
                           tools=['read', 'search', 'knowledge'] if prose else ['knowledge'] if read else [],
                           catalog=list(range(100, 92, -1)) if prose else [], scope=scope,
                           sources=sources, leak=False, generation=n, owner=True), kind
