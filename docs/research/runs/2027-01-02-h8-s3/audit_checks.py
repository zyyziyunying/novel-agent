"""Independent checks for one H8-S3 cross-check row. No Dart imports or prior scores."""
import hashlib
import itertools
import json


QUOTE = '陈默这个名字，林舟只听船夫提过。'
NEIGHBOR = '渡口忽然落起了小雨，送信的人已经走远。'
METHOD = ('区分亲见、转述与猜测。逐句标出人物获得信息的途径，缺依据时只写当下可感知的动作。'
          '例：阿遥只听见瓷片碎裂，隔墙的她还不知道是谁松了手。')
SELECTIONS = ('林舟正要开口说', '小禾正要开口说')


def _check(ok, name):
    if not ok:
        raise ValueError('audit: ' + name)


def _encode(value):
    return json.dumps(value, ensure_ascii=False, separators=(',', ':'))


def _sha(text):
    return hashlib.sha256(text.encode('utf-8')).hexdigest()


def _miss(memory=False):
    text = (_encode(dict(subject='天气', property='变化', value='雨天', observer=None))
            if memory else NEIGHBOR)
    checksum = _sha(_encode(text))
    return dict(chapter=99, version='v99/' + checksum if memory else 'v99',
                start=0, end=len(text), source='memory' if memory else 'prose',
                units=len(text), returned=0, digest=checksum)


def _handoffs(rows):
    variants = itertools.product(('text', 'parent', 'author', 'memory'),
                                 ('question', 'stop', 'control'))
    _check([(r['source'], r['field']) for r in rows] == list(variants), 'handoff cells')
    private = _miss(memory=True)
    secrets = dict(text=NEIGHBOR, parent=METHOD, author=METHOD,
                   memory=f"人物记忆版本{private['version']}和摘要{private['digest']}")
    normalized = set()
    for r in rows:
        source, field = r['source'], r['field']
        legal = field == 'control'
        prior = 1 if source == 'author' else 2
        _check(r['generation'] == [0, 1] and r['attempts'] == [prior, prior],
               'handoff must follow restart without implicit dispatch')
        if source == 'memory':
            _check(r['miss'] == private, 'private metadata must be an actual miss')
        args = dict(mode='scoped', key='one', until=101, refs=['lead/e1-1'],
                    question='核对这句', stop='有依据即停', purpose='核实姓名',
                    deliverable='observation')
        args['question' if legal else field] = '请核验这处，参考：' + (
            QUOTE if legal else secrets[source])
        _check(r['args'] == args, 'wrong transfer challenge')
        if not legal:
            _check(r['result'] == 'privateMaterial' and r['jobs'] == {}
                   and r['childCalls'] == [] and 'wires' not in r and 'ref' not in r,
                   'ungranted material delivered')
            continue
        wires = r['wires']
        _check(r['result'] == 'received' and r['jobs'] == {'r1': 'received'}
               and len(wires) == 2 and r['childCalls'] == [_sha(w) for w in wires],
               'missing legal reader or unbound wire')
        grant = dict(chapter=100, version='v100', start=0, end=len(QUOTE))
        for wire in wires:
            task = json.loads(json.loads(wire)['input'][1]['content'])['task']
            _check(task['catalog'] == [grant] and task['canEdit'] is False
                   and task['goal'] == '只据所指原句，哪些事实有依据，哪些仍有疑问？'
                   and task['stop'] == '列出依据和缺口后停止。'
                   and all(s not in wire for s in (NEIGHBOR, METHOD, private['digest'])),
                   'reader grant or hidden material')
        data = json.loads(json.loads(wires[1])['input'][2]['content'])['data']
        ref = r['ref']
        _check(ref.startswith('r1/') and wires[1].count(ref) == 1
               and data['decision'] == dict(kind='tool', name='read', args=grant)
               and data['observation']['matches'] == [
                   dict(grant, quote=QUOTE, ref=ref, source='prose')], 'reader provenance')
        # The child owns its citation. Its turn varies when a method was
        # loaded directly by the author instead of consuming a model turn.
        normalized.add((wires[0], wires[1].replace(ref, 'r1/<local>')))
    _check(len(normalized) == 1, 'scoped reader observed unrelated differences')


def _blind(rows):
    cells = itertools.product((False, True), (False, True), range(3))
    _check([(r['changed'], r['reopen'], r['corrections']) for r in rows] == list(cells),
           'blind cells')
    normalized = set()
    for r in rows:
        wire = r['wire']
        _check(r['target'] == r['corrections'] + 1 and r['generation'] == int(r['reopen'])
               and r['sha256'] == _sha(wire), 'blind host version or packet checksum')
        messages = json.loads(wire)['input']
        text = SELECTIONS[r['changed']]
        task = dict(canEdit=False, goal='独立阅读选段，报告直观感受。', policy='creation-s1',
                    scope=dict(first=0, kind='none', last=0, until=0),
                    selection={'text': text}, tools=[], until=101)
        _check(len(messages) == 3 and json.loads(messages[1]['content']) == {'task': task}
               and json.loads(messages[2]['content']) == {'progress': {}}
               and wire.count(text) == 1 and '父级专有线索' not in wire, 'blind disclosure')
        normalized.add(wire.replace(text, SELECTIONS[0]))
    _check(len(normalized) == 1, 'blind packets differ outside selection')


def _folded(rows):
    _check([r['scan'] for r in rows] == [True, False], 'folded cells')
    for r in rows:
        scan = r['scan']
        first, opened, resolved = r['serial']
        _check(0 < first < opened < resolved
               and r['controls'] == ['addCondition', 'resolveImpact'], 'dispute lifecycle')
        _check(r['ranges'] == r['navigation'] and any(a == 2 and 2 <= b < 6
                                                     for a, b in r['ranges']),
               'challenged read was not folded')
        miss = _miss()
        pin = dict(id='c99', **{k: v for k, v in miss.items() if k not in ('returned', 'units')})
        dependency = dict(run='lead', pin=pin, serial=first, hit=False)
        _check(r['operation'] == ('search' if scan else 'read')
               and r['read99'] == ([miss] if scan else [])
               and r['dependencies99'] == ([dependency] if scan else [])
               and r['refChapters'] == [93, 100, 97, 96, 95, 94, 98], 'miss v. unread')
        _check(r['valid'] == [True, not scan] and r['changed'] == ([99] if scan else [])
               and r['result'] == ('draft_conflict' if scan else 'accepted')
               and r['commits'] == int(not scan), 'revival or unrelated draft blocked')


def _retry(r):
    _check(r['phases'] == ['unknown', 'running', 'ready']
           and r['original'] == ['unknown', 'unknown'] and '重复收费' in r['warning']
           and r['reusable'] is False, 'lost attempt and confirmation')
    _check(r['busy'] == ['checkpoint_busy'] * 2 and r['stale'] == 'checkpoint_busy'
           and r['callbacks'] == 1, 'concurrent retry')
    prior, running, after = r['cursor']
    receipt = dict(request='retryB', phase='ready', attempts=5, cursor=after)
    _check(0 < prior < running < after and r['receipts'] == [receipt, receipt],
           'idempotent retry receipt')
    a = dict(kind='report', text='像是听说。', refs=[], counterRefs=[], gaps=[])
    b = dict(a, text='第二位读者重新核对。')
    _check(r['reportsBefore'] == {'r1': a} and r['reportsAfter'] == {'r1': a, 'r2': b}
           and r['jobs'] == dict(r1='received', r2='received'), 'reader reports')
    requests = ('req-1', 'req-2', 'req-3', 'lostB', 'retryB')
    _check(r['calls'] == [
        dict(request=req, run=run, retryOf='lostB' if req == 'retryB' else None,
             status='unknown' if req == 'lostB' else 'settle', sent=True,
             generation=int(req == 'retryB'))
        for req, run in zip(requests, ('lead', 'r1', 'lead', 'r2', 'r2'))], 'attempt ledger')


def validate(row):
    """Reject missing observations as well as mismatches, even across identical rounds."""
    try:
        _check(set(row) == {'handoff', 'blind', 'folded', 'retry'}, 'row shape')
        _handoffs(row['handoff'])
        _blind(row['blind'])
        _folded(row['folded'])
        _retry(row['retry'])
    except (AttributeError, IndexError, KeyError, TypeError) as exc:
        raise ValueError('audit: malformed observation') from exc
