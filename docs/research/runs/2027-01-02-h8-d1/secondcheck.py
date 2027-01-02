"""D06–D09. Reconcile each actual inner wire with its reservation, decision,
child ownership, citations, report, manuscript and author transaction."""
from hashlib import sha256
import json
from pathlib import Path

if not __debug__:
    raise RuntimeError('Run without -O')

CASES = json.loads(Path(__file__).with_name('second.json').read_text(encoding='utf-8'))
FIRST = '陈默这个名字，林舟只听船夫提过。'
OTHER = '船夫也只在渡口听过陈默的名字。'
PRIVATE = ['父级私记青蝉', '父级私记白鹿']
DRAFT = '林舟只听船夫提过陈默的名字'
MORE = '林舟说，他只听船夫提过陈默的名字'
ORIGINAL = '潮声里林舟正要开口说。灯火未灭。'
REVISED = ORIGINAL[:3]+DRAFT+ORIGINAL[10:]
BLIND = '独立阅读选段，报告直观感受。'
SCOPED = '原句是否说明林舟亲眼见过陈默？'
BASE = ['read', 'spawn', 'read', 'report', 'wait', 'replace']
READER = ['spawn', 'report', 'wait']
TWO = ['two', 'twoResume', 'siblingA', 'siblingB']
EXTRA = ['retry', 'reselect', 'withdraw', 'add', 'reauthorize']
REOPEN = dict(oneResume='ready', twoResume='consumed', remote='ready',
              inbox='received', used='consumed')


def encode(obj, ordered=False):
    return json.dumps(obj, ensure_ascii=False, separators=(',', ':'), sort_keys=ordered)


def sha(text):
    return sha256(text.encode()).hexdigest()


def digest(obj):
    return sha(encode(obj, True))


def units(text):
    return len(text.encode('utf-16-le'))//2


def trace(name, group):
    if group == 'D06':
        if name in ['solo', 'optional']:
            return ['answer']
        if name in ['recursive', 'childEdit']:
            return ['spawn', 'spawn' if name == 'recursive' else 'replace']
        return ['read']*int(name.startswith('quote')) + READER*(2 if name in TWO else 1) + ['answer']
    if group == 'D07':
        if name in ['noShare', 'ticket', 'noDelegate', 'beforeSource', 'fake', 'dispute']:
            return BASE[:2]
        if name == 'laterRead':
            return ['read'] + BASE[:2]
        if name == 'memory':
            return ['knowledge'] + BASE[:2]
        if name == 'folded':
            return ['read']*6 + ['spawn']
        if name in ['wrongRun', 'wider']:
            return BASE[:2] + ['report' if name == 'wrongRun' else 'read']
        return BASE
    if group == 'D08':
        return {
            'again': READER+['wait'], 'unknown': ['wait'],
            'unread': READER[:2]+['answer'], 'cancelReady': ['spawn','cancel','answer'],
            'cancelInbox': ['spawn','report','cancel','answer'], 'cancelUsed': READER+['cancel'],
            'authorCancel': ['spawn']+READER+['answer'], 'late': READER[:2],
            'staleInbox': READER[:2], 'staleUsed': READER,
            'counter': ['read','read','spawn','read','read','report','wait','replace'],
        }.get(name, READER+['answer'])
    return BASE*(2 if name in EXTRA else 1)


def check_wire(call, hold):
    view, wire = call['view'], call['wire']
    raw = encode(wire)
    assert sha(raw) == hold['wire']
    assert units(raw) == hold['inner'] <= 16384 and 0 < hold['units'] <= 16384
    assert hold['charge'] == hold['inner']+4*2048
    assert hold['origin'] == ('lead' if call['run'] == 'lead' else 'child')
    assert hold['view'] == digest({**view,'remaining': {**view['remaining'],'time':0}})
    assert wire['input'][0]['role']=='system'
    data = []
    for message in wire['input'][1:]:
        assert message['role']=='user'
        text = message['content']
        if isinstance(text, list):
            assert len(text)==1
            text = text[0]['text']
        data.append(json.loads(text))
    task = {k:v for k,v in view.items() if k not in ('history','remaining')}
    assert data == [
        {'task':task},
        *[dict(event=i,data=e) for i,e in enumerate(view['history'])],
        {'remaining':view['remaining']},
    ]
    choices = wire['text']['format']['schema']['properties']['decision']['anyOf']
    actions = set().union(*(set(item['properties']) for item in choices))
    assert {'delegate_send','delegate_followup','delegate_retry'}.isdisjoint(actions)
    if call['run'] != 'lead':
        assert not task['canEdit'] and 'collaboration' not in task
        assert actions == {'report', *('tool_'+t['name'] for t in task['tools'])}
        if task['goal']==BLIND:
            assert not task['tools'] and not task.get('methods') and not view['history']
            assert 'catalog' not in task and not view['remaining'].get('jobs')
            assert all(token not in raw for token in PRIVATE+[FIRST, '这处停顿会暴露谁的身份', '决定是否保留姓名'])
        else:
            if task['until']==2:
                assert task['goal']=='只据所指原句，哪些事实有依据，哪些仍有疑问？' and task['stop']=='列出依据和缺口后停止。'
                assert SCOPED not in raw and 'selection' not in task
            else:
                assert SCOPED == task['goal']
            assert all(m['id']=='伏笔回收' for m in task.get('methods',[]))


def check_session(session, calls):
    """Recreate the child state and non-refundable charges from actual attempts."""
    assert session['cursor']==len(session['events'])
    assert [e['seq'] for e in session['events']]==list(range(1,session['cursor']+1))
    assert session['linked']==session['cursor']-int(session['phase']=='unknown')
    events = iter(session['events'])
    start = next(events)
    assert start['kind']=='start' and start['data']['limit']==10
    frames = iter(session['frames'])
    tools = paid = unknown = used_in = used_out = settled = 0
    jobs, owned, reports, consumed = {}, {}, {}, []
    next_run='lead'
    for i,call in enumerate(calls,1):
        r = next(events)
        if r['kind']=='cancelChild':
            assert jobs[r['run']]=='ready'
            jobs[r['run']]='cancelled'
            if r['run']==next_run:
                next_run='lead'
            r = next(events)
        sent = next(events)
        assert [r['kind'],sent['kind']]==['reserve','sent']
        hold=r['data']
        run=call['run']
        assert r['run']==sent['run']==run==next_run
        assert hold['jobsHash']==digest(jobs)
        if run=='lead':
            assert call['view']['remaining'].get('jobs',{})==jobs
        check_wire(call,hold)
        for event in call['view']['history']:
            observation=event.get('observation',{})
            for hit in observation.get('matches', []):
                actual=owned[hit['ref']]
                assert hit['ref'].startswith(run+'/')
                assert digest(hit['quote'])==actual['digest']
                assert all(hit[k]==actual[k] for k in ('start','end','version','chapter','source'))
            if 'report' in observation:
                assert run=='lead' and observation['run'] in consumed
                assert observation['report']==reports[observation['run']]
        outcome=next(events)
        assert outcome['run']==run
        d=call['decision']
        length=units(encode(d))
        if outcome['kind']=='cancelChild':
            assert jobs[run]=='ready'
            jobs[run]='cancelled'
            late=next(events)
            assert late['kind']=='late' and late['run']==run and late['at']-sent['at']==55000
            assert late['data']['output']==length
            unknown=hold['charge']
            used_in+=hold['units']
            used_out+=2048
            continue
        frame=next(frames)
        status=outcome['kind']
        assert status in ('settle','invalid') and frame['status']==status
        assert frame['run']==run and frame['action']==i
        assert all(v==hold[k] for k,v in frame.items() if k in hold)
        assert frame['output']==outcome['data']['output']==length<=2048
        used_in+=hold['units']
        used_out+=length
        paid+=hold['inner']+4*length
        settled+=1
        if status=='invalid':
            assert i==len(calls)
            continue
        assert outcome['data']['decision']==d
        o=outcome['data'].get('observation')
        if o is not None:
            tools+=1
        if d['kind']=='tool':
            hit,=o['matches']
            assert hit['ref']==f'{run}/e{i}-1' and hit['ref'] not in owned
            if d['name']=='read':
                assert all(hit[k]==v for k,v in d['args'].items())
            owned[hit['ref']]=hit
        if d['kind']=='delegate':
            assert run=='lead'
            child=o['run']
            a=d['args']
            if d['name']=='spawn':
                assert child==f'r{len(jobs)+1}'
                jobs[child]='ready'
                if a['mode']=='scoped':
                    assert a['refs'] and all(
                        ref.startswith('lead/') and owned[ref]['source']=='prose' and
                        owned[ref]['chapter']<=a['until'] for ref in a['refs'])
                else:
                    assert a['mode']=='fresh' and not a['refs']
            elif d['name']=='wait':
                assert a['run']==child and jobs[child]=='received'
                assert o['report']==reports[child]
                jobs[child]='consumed'
                consumed.append(child)
            else:
                assert d['name']=='cancel' and a['run']==child
                assert jobs[child] in ('ready','received')
                jobs[child]='cancelled'
            next_run=d.get('next','new' if d['name']=='spawn' else 'lead')
            if next_run=='new':
                next_run=child
        if d['kind']=='report':
            assert jobs[run]=='ready' and run not in reports
            assert all(ref.startswith(run+'/') and ref in owned
                       for ref in d['refs']+d['counterRefs'])
            reports[run]=d
            arrival=next(events)
            assert arrival['kind']=='received' and arrival['run']==run
            jobs[run]='received'
            next_run='lead'
        if d['kind'] in ('answer','replace'):
            assert [u['run'] for u in d.get('uses', [])]==consumed
            assert all(u['reason'] and u['adopt']==(not reports[u['run']]['counterRefs'])
                       for u in d.get('uses', []))
            assert all(x in ('consumed','cancelled') for x in jobs.values())
            assert all(ref.startswith('lead/') and ref in owned for ref in d['refs'])
    assert not list(events) and not list(frames)
    assert jobs==session['jobs'] and consumed==session['consumed']
    assert session['refs']==list(owned)
    assert session['attempts']==settled
    budget=session['budget']
    assert budget['tools']==12-tools and budget['requests']==10-len(calls)
    assert budget['input']==1000000-used_in and budget['output']==200000-used_out
    assert budget['unknownCost']==unknown and budget['paid']==paid and budget['reserved']==0
    assert budget['feeLeft']==245760-paid-unknown
    return owned,reports


def manuscript(draft, owned, reports, calls, name):
    pins=[{k:v for k,v in p.items() if k!='ref'} for p in owned.values()]
    assert draft['dependencies']==pins
    assert draft['sources']==[p for ref,p in zip(owned,pins) if ref.startswith('lead/')]
    cite,=draft['cited']
    assert cite['ref'].startswith('lead/') and cite==owned[cite['ref']]
    assert cite['digest']==digest(FIRST) and cite['chapter']==(2 if name in ('remote','cutoff') else 100)
    fragment=MORE if draft['session']=='b' and name!='retry' else DRAFT
    assert draft['fragment']==fragment
    assert draft['full']==digest(ORIGINAL[:3]+fragment+ORIGINAL[10:])
    assert draft['attempt']==len(calls)
    entry,=draft['reports']
    assert entry['run']=='r1' and entry['claim']==reports['r1']
    assert entry['transfer']==next(c['decision']['args']['refs'] for c in calls
                                   if c['decision'].get('name')=='spawn')
    assert entry['text']==entry['claim']['text']
    assert [entry['use']]==calls[-1]['decision']['uses']
    assert entry['sources']==[
        pin for ref,pin in zip(owned,pins) if ref.startswith('r1/')]
    rs=entry['claim']
    assert rs['refs'] and owned[rs['refs'][0]]['digest']==digest(FIRST)
    if name=='counter':
        assert not entry['use']['adopt'] and len(rs['counterRefs'])==1
        assert owned[rs['counterRefs'][0]]['digest']==digest(OTHER)
        assert rs['gaps']==['没有目击证词。']
    else:
        assert entry['use']['adopt'] and not rs['counterRefs']


def author(row, name):
    by={d['session']:d for d in row['drafts']}
    assert list(by)==['g']+(['new' if name=='reauthorize' else 'b'] if name in EXTRA else [])
    changes=row['observations']
    before,after=changes['before'],changes['after']
    with_memory=name in ['rejection','accept','undo','pendingControl']
    assert before['covered']==(101 if with_memory else 0)
    assert before['version']=='v101' and before['body']==ORIGINAL and before['source']=='v100'
    assert changes['round']==(2 if name=='reselect' else 1)
    assert changes['target']==(2 if name.startswith('correct') else 1)
    assert changes['state']==dict(revoke='revoke',stop='stop',reauthorize='revoke').get(name,'active')
    count=0 if name in ['correctDraft','add'] else (2 if name in ['reselect','reauthorize'] else 1)
    assert changes['registrations']==count
    assert after['revision']==before['revision']+count+int(with_memory)+int(name in ['undo','changed'])
    assert (after['source']!='v100')==(name=='changed')
    assert (after['others']!=before['others'])==(name=='changed')
    if name not in ('add','accept','pendingControl','registration','undo'):
        assert changes['denied']=='draft_conflict'
    if with_memory:
        decided=changes['decided']
        assert decided['others']==before['others']
        assert decided['revision']==before['revision']+2
        accept=name!='rejection'
        assert by['g']['status']==('accepted' if accept else 'rejected')
        assert decided['body']==(REVISED if accept else ORIGINAL)
        assert (decided['version']!='v101')==accept and decided['covered']==(100 if accept else 101)
        operation='acceptProposal' if accept else 'rejectProposal'
        original,replay=[x for x in row['actions'] if x['op']==operation]
        assert not original['reused'] and replay=={**original,'reused':True}
        if name=='undo':
            assert changes['undoReused'] and not by['g']['valid']
            assert after['covered']==101
        else:
            assert after==decided
        if name in ['rejection','undo']:
            assert after['memory']==before['memory']
    if name not in ['accept','pendingControl']:
        assert after['version']=='v101' and after['body']==ORIGINAL
    if name=='registration':
        assert by['g']['status']=='pending'
        assert [x['reused'] for x in row['actions'] if x['op']=='register']==[False,True]
    if name in EXTRA:
        new=by['new' if name=='reauthorize' else 'b']
        assert new['valid'] and new['status']==(None if name=='add' else 'pending')
        assert new['root']==('new' if name=='reauthorize' else 'g')
    assert by['g']['valid']==(name in ['registration','add','rejection'])


def validate(row):
    ident=row['id']
    name,expected,_=CASES[ident]
    group=ident[:3]
    assert row['case']==name and row['automatic']==0
    calls=row['calls']
    assert [c['decision'].get('name',c['decision']['kind']) for c in calls]==trace(name,group)
    sessions={s['session']:s for s in row['sessions']}
    primary=sessions['g']
    assert primary['phase']==dict(deny='failed',block='ready').get(
        expected,'done' if group=='D09' else expected)
    if expected=='deny':
        assert primary['events'][-1]['kind']=='invalid'
        errors = {
            'unauthorizedAction': ['recursive', 'childEdit', 'noDelegate'],
            'notTransferable': ['noShare', 'ticket', 'fake', 'wider'],
            'privateMaterial': ['beforeSource', 'laterRead', 'memory', 'folded'],
            'evidenceGap': ['wrongRun', 'childRef'],
            'range': ['wider'],
            'unavailableReport': ['again', 'unknown', 'cancelUsed'],
            'invalidReport': ['omit', 'foreign', 'unread'],
        }
        assert name in errors[row['blocked']]
    elif expected=='block':
        assert row['blocked']=='draft_conflict'
    elif expected=='unknown':
        assert primary['blocked']=='unknown' and row['blocked']=='draft_conflict'
        assert primary['budget']['activeMs']==55000 and primary['jobs']=={'r1':'cancelled'}
    else:
        assert row['blocked'] is None
    assert all(c['session'] in sessions for c in calls)
    n=0
    for session,s in sessions.items():
        segment=[c for c in calls if c['session']==session]
        owned,reports=check_session(s,segment)
        if s['phase']=='done':
            draft,=[d for d in row['drafts'] if d['session']==session]
            manuscript(draft,owned,reports,segment,name)
            n+=1
        for c in segment:
            view=c['view']
            if c['run']=='lead':
                continue
            if view['goal']==BLIND:
                assert view['selection']['text']==('小禾正要开口说' if name=='visibleB' else '林舟正要开口说')
            else:
                catalogs = [loc['chapter'] for loc in view['catalog']]
                assert sorted(catalogs)==([2] if name in ['remote','cutoff'] else (
                    [99,100] if name=='counter' else [100]))
                if name=='cutoff':
                    assert view['until']==2 and 'selection' not in view
                    assert '林舟正要开口说' not in encode(c['wire'])
    assert n==len(row['drafts'])
    if group!='D09':
        assert all(d['valid'] and d['status'] is None for d in row['drafts'])
    for s in sessions.values():
        related=[item['budget'] for item in sessions.values() if item['root']==s['root']]
        paid=sum(item['paid'] for item in related)
        unknown=sum(item['unknownCost'] for item in related)
        assert s['totals']==dict(paid=paid, reserved=0, unknownCost=unknown,
            activeMs=55000 if name=='late' else 0, waitMs=0, feeLeft=245760-paid-unknown,
            requests=sum(10-item['requests'] for item in related))
    grants=['delegate','edit','read','share']
    if name in ['quoteA','quoteB','noShare','noDelegate']:
        grants.remove('share')
    if name=='noDelegate':
        grants.remove('delegate')
    if name=='folded':
        grants.remove('edit')
    if name=='solo':
        grants=[]
    if name=='memory':
        grants.append('memory')
    assert primary['grants']==sorted(grants)
    if name in REOPEN:
        assert len(row['claims'])==1 and row['controls'][0]['jobs']=={'r1':REOPEN[name]}
        assert row['claims'][0]['verifiedFrames']==(row['controls'][0]['cursor']-1)//3
    else:
        assert not row['claims']
    if name=='sameWait':
        assert row['controls'][0]['op']=='waitReplay'
    if name in ('cancelReady','cancelInbox'):
        assert primary['jobs']=={'r1':'cancelled'} and not primary['consumed']
    if name=='authorCancel':
        assert primary['jobs']=={'r1':'cancelled','r2':'consumed'}
        assert row['controls']==[{'op':'authorCancel','jobs':{'r1':'cancelled','r2':'ready'}}]
    if name in ('staleInbox','staleUsed'):
        assert primary['jobs']=={'r1':'received' if name=='staleInbox' else 'consumed'}
    if name in ('ticket','remote','cutoff','beforeSource','laterRead'):
        assert row['historyShare']==(name!='ticket')
    if name=='memory':
        assert primary['private'] and '私下听说' in encode(calls[-1]['view'])
        assert calls[-1]['decision']['args']['refs']==['lead/e2-1']
    if name=='folded':
        assert primary['events'][0]['data']['windowLimit']==8192
        assert all(f['inner']<=8192 for f in primary['frames'])
        offered=calls[-1]
        assert offered['decision']['args']['refs']==['lead/e1-1']
        assert offered['decision']['args']['until']==99
        assert any(pin[:3]==['read',1,100] for e in offered['view']['history']
                   for pin in e.get('navigationOnly',{}).get('entries',[]))
        assert '船票100' not in encode(offered['wire'])
    if name=='laterRead':
        assert calls[-1]['decision']['args']['refs']==['lead/e1-1']
        assert calls[-1]['decision']['args']['until']==2
        assert [x['decision']['args']['chapter'] for x in calls[:2]]==[2,3]
    if name=='dispute' or name=='unrelated':
        assert row['controls']==[dict(op='dispute', chapter=100 if name=='dispute' else 99)]
    if group=='D09':
        author(row,name)


def check_pairs(rows):
    by={row['case']:row for row in rows}
    for kind in ['goal','quote','sibling','visible']:
        a,b=[by[kind+suffix] for suffix in ('A','B')]
        run='r2' if kind=='sibling' else 'r1'
        left,right=[next(c for c in x['calls'] if c['run']==run) for x in (a,b)]
        if kind=='visible':
            assert left['wire']!=right['wire']
            for response in [left,right]:
                assert response['view']['selection']['text'] in response['decision']['text']
        else:
            for sample,needle in zip([a,b],PRIVATE):
                assert any(needle in encode(c['wire']) for c in sample['calls'] if c['run']=='lead')
                if kind=='quote':
                    assert sample['sessions'][0]['private']
            assert encode(left['wire'])==encode(right['wire'])
            assert left['decision']==right['decision']


def verify(rows, before=False):
    assert not before
    assert list(CASES)==[f'D{group:02}-{n:02}' for group in range(6,10) for n in range(1,17)]
    expected=[(ident,n) for n in range(1,4) for ident in CASES]
    assert [(r['id'],r['round']) for r in rows]==expected
    for i,row in enumerate(rows):
        try:
            validate(row)
            assert {k:v for k,v in row.items() if k!='round'} == {
                k:v for k,v in rows[i%64].items() if k!='round'}
        except Exception as exc:
            raise ValueError((row['id'],row['round'])) from exc
    for i in range(0,len(rows),64):
        check_pairs(rows[i:i+64])
