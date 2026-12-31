"""Offline H8.2 verifier. Rebuild each prefix independently from H8.1's public inputs."""
import argparse
import hashlib
import itertools
import json
import runpy
from collections import Counter, defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
OLD = HERE.parent / '2026-12-31-h81'
if not __debug__:
    raise RuntimeError('This verifier requires Python assertions')
assert hashlib.sha256((HERE/'cases.json').read_bytes()).hexdigest() == '714be177b7fcad8b8395e690be454dadae352c532cc8310a58d53dc5ab892ad8'
RULES = json.loads((HERE/'cases.json').read_text())
manifest = OLD/'SHA256SUMS'
assert hashlib.sha256(manifest.read_bytes()).hexdigest() == 'd1f2ba0fe13c2a7083a67cefd19f8752f19eb3c27fb88bf9f423d0d5d8348336'
for source in manifest.read_text().splitlines():
    expected_hash, name = source.split(None, 1)
    assert hashlib.sha256((HERE.parents[3]/name).read_bytes()).hexdigest() == expected_hash, name
BASE = runpy.run_path(str(OLD/'verify.py'))
digest, encode, units, message = (BASE[k] for k in ['digest','encode','units','message'])
read, p95 = BASE['read'], BASE['percentile']


def matches(event):
    return event['observation']['matches']


def source(event):
    h = matches(event)[0]
    return [h[k] for k in ('chapter','version','start','end','source')]


def nav(block, start):
    entries = []
    for event in block:
        obs = event['observation']
        assert not obs['truncated']
        if matches(event):
            item = ['read',1,*source(event)]
        elif obs['scanned']:
            item = ['located',1,'search',len(obs['scanned'])]
        else:
            item = ['missing',1,'search',obs['gap'],event['decision']['args']['query']]
        if item[0] != 'missing' and entries and item[0] == entries[-1][0] and item[2:] == entries[-1][2:]:
            entries[-1][1] += 1
        else:
            entries.append(item)
    assert sum(e[1] for e in entries) == len(block)
    return {'navigationOnly':dict(first=start+1,last=start+len(block),rule='evidence-2',entries=entries)}


def render(t, turns, events, hidden):
    visible, groups, ranges = [], 0, []
    msgs = t['input'].copy()
    marks = [1]
    for archived, positions in itertools.groupby(range(len(events)), hidden.__contains__):
        positions = list(positions)
        a, b = positions[0], positions[-1]+1
        if archived:
            visible.append(nav(events[a:b],a))
            ranges.append([a+1,b])
        else:
            visible.extend(events[a:b])
    refs = []
    for i, e in enumerate(visible):
        if 'observation' in e:
            groups += 1
            if groups in (1,3,7):
                marks.append(len(msgs))
            refs.extend(h['ref'] for h in matches(e))
        msgs.append(message(event=i,data=e))
    left = turns-len(events)
    msgs.append(message(remaining=dict(tools=left,decisions=left+1,
                                       readUnitsPerQuery=4096,time=10000-len(events))))
    for i in marks:
        part = dict(type='input_text',text=msgs[i]['content'],prompt_cache_breakpoint={'mode':'explicit'})
        msgs[i] = dict(role='user',content=[part])
    text = encode(dict(t,input=msgs,prompt_cache_options={'mode':'explicit'}))
    return units(text),text.encode(),refs,ranges


def project(t, raw, turns, cap, split, old, held=()):
    chosen = old
    selected = render(t,turns,raw,old)
    before = selected[0]
    if before*5 >= cap*4:
        # Work only from events already present; never use expected refs.
        keep = {len(raw)-1,len(raw)-2,*held}
        reads = [i for i,e in enumerate(raw) if matches(e)]
        if reads:
            keep.add(reads[0])
        last = {tuple(source(raw[i])):i for i in reads}
        keep.update(sorted(last.values())[-3:])
        if split:
            keep.add(max(i for i,e in enumerate(raw) if e['decision']['name']=='search'))
        assert not keep & old
        candidate = old.copy()
        for allowed, group in itertools.groupby(range(len(raw)), lambda i: i not in keep):
            if not allowed:
                continue
            block = set(group)
            if block <= old:
                continue
            candidate.update(block)
            trial = render(t,turns,raw,candidate)
            if trial[0] < selected[0]:
                chosen, selected = candidate.copy(), trial
            if selected[0]*5 <= cap*3:
                break
    return chosen, selected, before


def reconstruct(key, lane, data):
    n, profile, turns, cap = key
    split = lane == 'split'
    t = BASE['template'](n,split)
    raw, proofs, sources, rows = [], [], [], []
    hidden, segment, total, peak, sent = set(),0,0,0,0
    fixed = BASE['tape'](n,data,split)
    for i, (event, _, response) in enumerate(itertools.islice(fixed,turns),1):
        raw.append(event)
        for h in matches(event):
            pin = h.copy()
            pin.update(sequence=i,digest=digest(pin.pop('quote')))
            sources.append(pin)
        mask,(size,wire,visible,ranges),before = project(t, raw, turns, cap, split, hidden)
        if not mask:
            assert wire == BASE['wire'](t,raw,[],turns)[0].encode()
        assert hidden <= mask and set(response.get('refs',[])) <= set(visible)
        assert not any(x in visible for j in mask for x in [h['ref'] for h in matches(raw[j])])
        segment += int(mask != hidden)
        hidden = mask
        scan = (n-1)*2000 if event['decision']['name']=='search' else 0
        rows.append([size,len(wire),before,len(mask),segment,len(visible),len(sources),
                     scan,447 if matches(event) else 0])
        proofs.append(dict(wire=hashlib.sha256(wire).hexdigest(), ranges=ranges,
                           response=response if size<=cap else None, balance=20000000-total))
        if size > cap:
            break
        peak = max(peak,size)
        total += size
        sent += 1
    assert sent == turns or rows[-1][0] > cap
    return dict(result='complete' if sent==turns else 'inputLimit', delivered=sent,
                peak=peak,total=total,sources=digest(sources),proof=digest(proofs),
                last=proofs[-1],reread=dict(attempts=0,units=0,readUs=0)), rows


def matrix(path, detail=False):
    assert RULES['rule']=='evidence-2' and RULES['samples']==3
    assert RULES['recentActions']==2 and RULES['recentSources']==3
    assert RULES['thresholdPercent']==[80,60]
    limits = RULES['limits']
    assert limits == dict(primary=16384,maxNew80=960000,maxDistinct20Percent=95,
                          maxRepeatDirect80={'100':716671,'1000':718907},warmGroupP95Us=10000,
                          minComplete={'8192':4,'16384':24,'32768':24},
                          reread={'short':[0,0],'repeat':[0,0],'20':[1,447],'80':[2,894]})
    def key(r):
        return r['chapters'],r['profile'],r['turns'],r['cap']
    controls = {key(r):r for r in read(OLD/'matrix.jsonl') if r.get('compress') and not r['sample']}
    series = defaultdict(list)
    for r in read(path):
        series[key(r)].append(r)
    assert set(series)==set(controls) and len(series)==36
    completed, original, status = Counter(),Counter(),Counter()
    counts, hot, cold, costs = Counter(),[],[],[]
    times = defaultdict(list)
    for k, samples in series.items():
        n, profile, turns, cap = k
        data = list(BASE['probes'](n,profile))
        assert [s['sample'] for s in samples]==[0,1,2]
        for s in samples:
            assert s['probes']==digest(data)
            fields = {'chapters','profile','turns','cap','sample','probes','direct','split'}
            if turns==20 and cap==8192:
                fields.add('probeUs')
                pairs = s['probeUs']
                assert len(pairs)==len(data)==80
                for pair, (_,pin) in zip(pairs,data):
                    assert len(pair)==2 and all(type(v) is int and v>=0 for v in pair)
                    assert pin or pair[1]==0
                    if s['sample']:
                        times[n,'locate'].append(pair[0])
                        if pin:
                            times[n,'read'].append(pair[1])
            assert set(s)==fields
        for lane in BASE['LANES']:
            expected, frames = reconstruct(k,lane,data)
            group = []
            for sample, s in enumerate(samples):
                row = s[lane]
                actual = row['frames']
                assert [v[:9] for v in actual]==frames,(k,lane,'frame mismatch')
                assert all(len(v)==13 and all(type(x) is int and x>=0 for x in v) for v in actual)
                found = {name:value for name,value in row.items() if name!='frames'}
                assert digest(found)==digest(expected),(k,lane,found,expected)
                counts['frames']+=len(actual)
                counts['delivered']+=row['delivered']
                if sample:
                    hot.extend(actual)
                    group.extend(v[9] for v in actual)
                else:
                    cold.extend(actual)
            assert p95(group)<=10000,(k,lane,p95(group))
            costs.append((p95(group), k, lane))
            b = controls[k][lane]
            assert expected['delivered']>=b['delivered'],(k,lane,'earlier refusal')
            if expected['result']=='complete':
                completed[cap]+=1
            if b['result']=='complete':
                original[cap]+=1
                assert expected['total']<=b['total'],(k,lane,'input regression')
                status['lower' if expected['total']<b['total'] else 'equal']+=1
            elif expected['result']=='complete':
                status['newly complete']+=1
            else:
                status['later' if expected['delivered']>b['delivered'] else 'same refusal']+=1
            if cap>=16384:
                assert expected['result']=='complete'
            if cap==16384 and turns==80:
                ceiling = (limits['maxRepeatDirect80'][str(n)] if profile=='repeat' and lane=='direct'
                           else limits['maxNew80'])
                assert expected['total']<=ceiling
            compare = cap==16384 and turns==20 and profile=='distinct'
            if compare or detail:
                t = BASE['template'](n,lane=='split')
                events = [e for e,_,_ in itertools.islice(BASE['tape'](n,data,lane=='split'),turns)]
                full = sum(units(BASE['wire'](t,events[:i],[],turns)[0]) for i in range(1,turns+1))
            if compare:
                assert expected['total']*100 <= full*95
            if not any(v[3] for v in frames) and not b['last']['ranges']:
                assert expected['last']['wire']==b['last']['wire']
            if detail:
                gain = ('%.2f%%'%(100-100*expected['total']/full)
                        if expected['result']=='complete' else 'n/a')
                print(*k,lane,'delivered',b['delivered'],'->',expected['delivered'],
                      'peak',expected['peak'],'total',expected['total'],'last',frames[-1][:7],
                      'scans',sum(v[7] for v in frames),'read',sum(v[8] for v in frames),
                      'buildP95',p95(group),'full',full,'saved',gain,
                      'old last units',b['frames'][-1][0],'same frame',frames[len(b['frames'])-1][0])
    for cap, minimum in limits['minComplete'].items():
        assert completed[int(cap)]>=minimum
    print('PASS matrix',len(series)*2,'x3',dict(counts),'complete (of 24)',dict(completed))
    print('previous',dict(original),'change',dict(status))
    print('max warm build P95 us',max(costs))
    for name,batch in [('first',cold),('warm',hot)]:
        print(name,len(batch),'build / verify / append / script us (P50, P95, max)',
              *[(p95(values,.5),p95(values),max(values)) for values in zip(*(v[9:] for v in batch))])
    for (n,kind), values in times.items():
        assert len(values)==(480 if kind=='locate' else 448)
        print(n,kind,len(values),'warm P95 us',p95(values))


def recall():
    """Reproduce E03, including the periods with no visible witness."""
    data = list(BASE['probes'](100,'distinct'))
    events = [e for e,_,_ in BASE['tape'](100,data,False)]
    events[0],events[1] = events[1],events[0]
    t = BASE['template'](100,False)
    hidden, hidden_at, proof, sizes = set(), [], [], []
    for i in range(1,81):
        # The original event keeps its sequence and ID. A new grant would
        # have produced a different wire fingerprint and different refs.
        if i==70:
            assert 1 in hidden
            hidden.remove(1)
        hidden,(size,wire,refs,ranges),_ = project(
            t,events[:i],80,16384,False,hidden,(1,) if i>=70 else ())
        if 1 in hidden:
            hidden_at.append(i)
            assert BASE['PLAN']['first'].encode() not in wire
        if i>=70:
            assert 'e1' in refs
        response = (dict(kind='answer',text='林舟只听船夫提过陈默的名字。',refs=['e1'])
                    if 'e1' in refs else dict(kind='ask',text='已读范围缺少证词。'))
        proof.append(dict(wire=hashlib.sha256(wire).hexdigest(),ranges=ranges,response=response))
        sizes.append(size)
    assert hidden_at == list(range(min(hidden_at),70))
    assert max(sizes)<=16384 and sum(sizes)<=960000
    original = data[0][1]
    pin = {k:v for k,v in original.items() if k!='quote'}
    return dict(at=70,hiddenFrom=min(hidden_at),pin=pin,source=digest(original),
                proof=digest(proof),dependencies=len(events),calls=len(sizes),
                total=sum(sizes),peak=max(sizes),reread=dict(attempts=1,units=units(original['quote'])))


def special(path):
    entries = read(path)
    ids = [r['id'] for r in entries]
    assert ids==list(RULES['checks'])==[f'E{i:02d}' for i in range(1,13)]
    loaded = {row.pop('id'):row for row in entries}
    micros = loaded['E03'].pop('sqliteUs')
    assert type(micros) is int and micros>=0
    zero = dict(attempts=0,units=0)
    refused = dict(attempts=1,units=0)
    stale, limited = 'staleProjection','rereadLimit'
    direct = BASE['template'](100,False)
    split = BASE['template'](100,True)
    def trail(profile, is_split, count):
        data = list(BASE['probes'](100,profile))
        return list(itertools.islice(BASE['tape'](100,data,is_split), count))
    repeated = [e for e,_,_ in trail('repeat',True,80)]
    independent = [e for e,_,_ in trail('distinct',False,20)]
    dirs,view,_ = project(split,repeated,80,16384,True,set())
    assert len(view[2])==2 and 79 not in dirs
    folded,view,_ = project(direct,independent,20,16384,False,set())
    assert 1 in folded and 'e2' not in view[2]
    # The dynamic tails of the directed probes use single digit allowances.
    # For E11 the full material is held; only the encoded length matters.
    size = render(direct,20,independent,set())[0]
    assert size>16384
    edits,prev,mask,events = [],None,set(),[]
    for i,(event,_,answer) in enumerate(trail('mixed',True,40),1):
        events.append(event)
        mask,view,_ = project(split,events,i,16384,True,mask)
        assert set(answer.get('refs',[]))<=set(view[2])
        if prev!=answer['text']:
            assert i==1 or event['decision']['name']=='read'
            edits.append(i)
        prev = answer['text']
    expected = {
        'E01':dict(cursor=len(repeated),latest=repeated[-1]['decision']['args']['query'],
                   old='foreignLocation',duplicate='noProgress',reread=zero,folded=len(dirs)),
        'E02':dict(dependencies=len(independent),folded=len(folded),reason='evidenceGap'),
        'E03':recall(),
        'E04':dict(kept=['e2','e3','e4'],folded=25-1-3-3,reread=zero),
        'E05':dict(changed=edits,answer=prev,folded=len(mask)),
        'E06':dict(before='ask',after='answer',term='空05',until=99),
        'E07':dict(reason='draft_conflict',next=stale,reread=refused),
        'E08':dict(revoked=stale,narrowed=stale,disputedFact='draft_conflict',costs=[refused]*3),
        'E09':dict(partial='invalidReport',borrowed='evidenceGap',owners=['r2','r1'],
                   uses=[dict(run='r2',adopt=False,reason='不采纳删名'),
                         dict(run='r1',adopt=True,reason='允许听说')]),
        'E10':dict(before=stale,calls=0,late=stale),
        'E11':dict(reason='inputLimit',units=size,calls=0,required=20),
        'E12':dict(limits=[limited]*3,duplicate='invalidReread',foreign='invalidReread',
                   costs=[zero,dict(attempts=1,units=447),dict(attempts=2,units=894),
                          dict(attempts=2,units=447),refused]),
    }
    for key in ids:
        assert digest(loaded[key])==digest(expected[key]),(key,loaded[key],expected[key])
    print('PASS special',len(ids),'including 80 E03 frames, SQLite reread us',micros)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('matrix','special','author'):
        parser.add_argument('--'+name, type=Path, default=HERE/(name+'.jsonl'))
    parser.add_argument('--detail',action='store_true')
    args = parser.parse_args()
    BASE['author'](args.author)
    assert args.author.read_bytes()==(OLD/'author.jsonl').read_bytes()
    special(args.special)
    matrix(args.matrix, args.detail)


if __name__=='__main__':
    main()
