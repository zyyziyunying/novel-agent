"""Reconstruct citations, dispatches and author effects from the synthetic record."""
from collections import Counter
import hashlib
import json


def check(value, reason):
    if not value:
        raise ValueError('chapter 101: ' + reason)


def encode(value):
    return json.dumps(value, ensure_ascii=False, separators=(',', ':'))


def digest(value):
    return hashlib.sha256(encode(value).encode()).hexdigest()


def messages(frame):
    for message in frame['input'][1:]:
        item = message['content']
        yield json.loads(item if isinstance(item, str) else item[0]['text'])


def pin(spec, version):
    source = spec['early' if version == 'v2' else 'late']
    return dict(id='c2', chapter=2, version=version, start=0, end=len(source),
                source='prose', digest=digest(source))


def check_source(frame, key, source, ref):
    # A chapter number or a quote alone would also match the wrong version.
    content = list(messages(frame))
    shown = content[1]['data']['observation']
    expected = {k: key[k] for k in ('chapter', 'version', 'start', 'end', 'source')}
    check(shown['matches'] == [dict(expected, ref=ref, quote=source)] and
          shown['scanned'] == [dict(expected, units=len(source), returned=len(source),
                                    digest=key['digest'])] and not shown['truncated'], 'read evidence')


def calls(row, path, spec):
    attempts, frames = row['attempts'], row['frames']
    changed = path in ('changed', 'registered', 'complete')
    retried = path not in ('changed', 'abandon')
    prior = ['lead', 'lead', 'r1', 'r1', 'lead', 'r2']
    if retried:
        prior += ['r2', 'lead', 'lead', 'lead']
    elif path == 'abandon':
        prior += ['lead', 'lead']
    expected = [('g', i, actor) for i, actor in enumerate(prior, start=1)]
    if changed:
        expected += [('fresh', 1, 'lead'), ('fresh', 2, 'lead')]
    n = len(expected)
    check(len(frames) == len(attempts) == n and row['automatic'] == 0, 'implicit or missing call')
    check(len({a['request'] for a in attempts}) == n, 'duplicate request')
    for i, (attempt, frame, identity) in enumerate(zip(attempts, frames, expected)):
        check(attempt['day'] == ('2027-01-02' if i < 6 else '2027-01-03'), 'day boundary')
        size = len(encode(frame).encode('utf-16-le')) // 2
        check(0 < size == attempt['inner'] <= 16384 and digest(frame) == attempt['wire'],
              'actual input')
        check((attempt['session'], attempt['action'], attempt['run']) == identity, 'actor / order')
        check(attempt['status'] == ('unknown' if i == 5 else 'settle') and
              attempt.get('retryOf') == ('original-b' if i == 6 and retried else None),
              'uncertain attempt')
    check(attempts[5]['request'] == 'original-b' and
          (not retried or (attempts[6]['request'] == 'retry-b' and frames[5] == frames[6])),
          'blind retry')
    opened = row['opened']
    check(opened['jobs'] == dict(r1='received', r2='ready') and opened['phase'] == 'unknown'
          and opened['implicit'] == 0 and opened['calls'] == 6 and '重复收费' in opened['warning']
          and set(opened['options']) == {'lookup', 'confirmRetry', 'cancelChild', 'stop'},
          'reopen')
    check(opened['report'] == dict(kind='report', text='只说听守灯人转述。', refs=['r1/e3-1'],
                                   counterRefs=[], gaps=[]), 'delivered report')
    early = pin(spec, 'v2')
    check_source(frames[1], early, spec['early'], 'lead/e1-1')
    check_source(frames[3], early, spec['early'], 'r1/e3-1')
    blind = list(messages(frames[5]))
    a, b = spec['selection']
    check(blind == [{'task': {
        'canEdit': False, 'goal': '独立阅读选段，报告直观感受。', 'policy': 'creation-s1',
        'scope': dict(first=0, kind='none', last=0, until=0),
        'selection': {'text': spec['original'][a:b]}, 'tools': [], 'until': 101,
    }}, {'progress': {}}] and not any(
        word in encode(frames[5]) for word in ['守灯人', '渡船名册', '船夫', '陈默']), 'blind disclosure')
    if changed:
        check_source(frames[-1], pin(spec, row['change']['head']), spec['late'], 'lead/e1-1')
        check('守灯人' not in encode(frames[-1]), 'old testimony imported')
    usage = row['usage']
    check(usage['attempts'] == n and usage['unknownResults'] == 1 and usage['unavailable'] == 0
          and all(usage[key] == dict(unknown=n, receipt=None, estimate=None)
                  for key in ['inputTokens', 'outputTokens', 'cacheReadTokens', 'cacheWriteTokens',
                              'usdMicros']), 'missing usage was monetized')
    return len(prior)


def draft(row, key, spec, at, consume):
    d = row[key]
    version = 'v2' if key == 'g' else row['change']['head']
    src = pin(spec, version)
    check(d['cited'] == dict(src, ref='lead/e1-1') and
          d['fragment'] == spec['oldFragment' if key == 'g' else 'newFragment'], 'citation / claim')
    check_source(row['frames'][at], src, spec['early' if key == 'g' else 'late'], 'lead/e1-1')
    expected = ['lead', 'r1'] if key == 'g' else ['lead']
    check([x['run'] for x in d['reads']] == expected and all(
        x['pin'] == src and x['serial'] > 0 and x['hit'] for x in d['reads']), 'actual readers')
    if key == 'fresh' and 'g' in row:
        check(d['reads'][0]['serial'] > row['g']['reads'][0]['serial'] and
              d['proposal'] != row['g']['proposal'], 'old authority recycled')
    jobs = {'r1': 'consumed', 'r2': 'consumed' if 'r2' in consume else 'cancelled'} if consume else {}
    reports = d['reports']
    check(d['jobs'] == jobs and d['consumed'] == consume and
          [r['run'] for r in reports] == consume, 'lost or repeated report')
    taken = [x['data'] for x in messages(row['frames'][at])
             if x.get('data', {}).get('decision', {}).get('name') == 'wait']
    check(len(taken) == len(consume), 'report not consumed')
    for report, action in zip(reports, taken):
        actor = report['run']
        grant = actor == 'r1'
        claim = row['opened']['report'] if grant else dict(
            kind='report', text='这句没有说明两人见过。', refs=[], counterRefs=[], gaps=[])
        check(action['observation'] == dict(run=actor, report=claim) and
              report['text'] == claim['text'] and report['claim'] == claim and
              report['transfer'] == (['lead/e1-1'] if grant else []) and
              report['sources'] == ([src] if grant else []) and
              report['use'] == dict(run=actor, adopt=True, reason='转述与原句相符' if grant else '没有亲见的依据'),
              'report proof or disposition')
    check(d['proposal'] == f"proposal-{d['committed']}", 'registration')


def validate(row, path, spec):
    stop = path in ('reject', 'stop', 'revoke')
    change = path in ('complete', 'changed', 'registered')
    prior = calls(row, path, spec)
    commands = ['start']
    ops = ['authorizeAndStart', 'openNextDay', 'lookupB']
    if path != 'changed':
        cancel = path == 'abandon'
        ops += ['cancelB', 'resume'] if cancel else ['confirmRetryB']
        if cancel:
            commands.append('cancelChild')
        draft(row, 'g', spec, prior-1, ['r1'] if cancel else ['r1', 'r2'])
        ops.append('register')
        commands.append('register')
    if change:
        c = row['change']
        check(c['coverage'] == [1, 102] and c['changed'] == [2] and c['calls'] == 0
              and c['denied'] == ('retry' if path == 'changed' else 'accept')
              and c['blocked'] == 'draft_conflict' and c['head'] != 'v2', 'source change')
        if path == 'changed':
            check(row['veto'] == ['checkpoint_busy', 'draft_conflict'] and 'g' not in row,
                  'old confirmation survived change')
        gaps = list(range(3, 101)) if path == 'registered' else []
        check(row['reviewAfterChange'] == gaps and row['reextracted'] == [2] + gaps,
              'unverified dependencies hidden')
        draft(row, 'fresh', spec, -1, [])
        commands += ['saveChapter', 'rebuildMemory', 'start', 'register']
        ops += ['saveChapter2', 'rebuildMemory', 'authorizeAndStart', 'register']
    controls = row['transactions']
    check(all(not t.get('reused', False) for t in controls), 'duplicate author operation')
    for t in controls:
        if t['op'] == 'register':
            d = row[t['draftSession']]
            check(d['proposal'] == t['proposal'] and d['committed'] == t['revision'], 'wrong proposal')
        if t['op'] == 'saveChapter':
            check(row['change']['head'] == f"version-{t['revision']}", 'chapter 2 revision')
    before = row['book' if stop else 'before']
    check(before['body'] == spec['original'] and before['versions'] == 1
          and before['head'] == 'v101' and before['coverage'] == 102 and not before['review']
          and before['downstream'] == spec['downstream'], 'premature publication')
    if stop:
        check((row['goal'], row['proposal']) == (
            ('active', 'rejected') if path == 'reject' else (path, 'pending'))
            and 'accepted' not in row, 'control ineffective')
        commands.append('rejectProposal' if path == 'reject' else path)
        ops.append(path)
    else:
        post = row['accepted']
        selected = row['fresh' if change else 'g']
        pos, end = spec['selection']
        expected = spec['original'][:pos] + selected['fragment'] + spec['original'][end:]
        rev = before['revision'] + 1
        receipt = dict(request='decision', work=spec['work'], committed=rev,
                       proposal=selected['proposal'], decision='acceptProposal', version=f'version-{rev}')
        check(row['receipt'] == receipt and before['revision'] == selected['committed'] and
              post == dict(before, head=receipt['version'], body=expected, coverage=100, versions=2,
                           revision=rev, review=True), 'partial, repeated or out-of-range edit')
        def facts(adopted):
            name = '渡船名册' if change else '守灯人'
            memories = [(2, row['change']['head'] if change else 'v2', name,
                         spec['late' if change else 'early']),
                        (101, post['head'] if adopted else 'v101',
                         name if adopted else '正要开口', expected if adopted else spec['original']),
                        (102, 'v102', '放下船桨', spec['downstream'])]
            return [dict(chapterId='c'+str(num), versionId=version, value=value,
                         evidence=dict(start=body.index(value), end=body.index(value)+len(value), text=value))
                    for num, version, value, body in memories]
        check(row['factsBefore'] == facts(False) and row['factsAfter'] == facts(True),
              'memory facts or active versions')
        ops.append('accept')
        if path in ('complete', 'after', 'before'):
            pre = path == 'before'
            check(row['kill'] == dict(op='accept', edge='before' if pre else 'after',
                                      callbacks=0, exit=-9) and
                  row['priorReceipt'] == (None if pre else receipt), 'wrong commit edge')
            ops += ['reopen', 'lookupDecision']
            if pre:
                ops.append('confirmOriginal')
        if path not in ('complete', 'after'):
            commands.append('acceptProposal')
        commands.append('rebuildMemory')
        ops.append('rebuildMemory')
        check(row['rebuilt'] == dict(coverage=102, reviews=row.get('reviewAfterChange', []) + [102],
                                     check='missing', calls=[101]), 'lost review after rebuild')
        if path == 'undo':
            check(row['factsRestored'] == facts(False), 'memory undo')
            u = row['restored']
            check(u == dict(before, check='met', reviews=[102], review=True, versions=2,
                            revision=post['revision'] + 2), 'undo lost history')
            commands.append('restoreVersion')
            ops.append('undo')
    check([t['op'] for t in controls] == commands and row['operations'] == ops,
          'author command sequence')
    return dict(attempts=len(row['attempts']), authorSteps=len(ops), authorSequence=ops,
                confirmations=ops.count('confirmRetryB'), grants=ops.count('authorizeAndStart'),
                implicit=row['automatic'], callsByActor=dict(Counter(a['run'] for a in row['attempts'])),
                reviewCount=len(row.get('reviewAfterChange', [])))

