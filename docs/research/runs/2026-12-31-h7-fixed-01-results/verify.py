"""Reconcile fixed-01 sequential receipts against the original two sets of seals."""
import hashlib
import json
from pathlib import Path
import sys

FROZEN = 'c9b2fe281002d016a489d9ae2bc9713fb4682b2e78addd5b2ef29d7ef1a0d485'
RECEIPTS = '400ee0e031d800ce84bdf1611cc353f71d1a6fb04a35905908e8abc8eb8f546e'
ROOT = Path.cwd()
RUN = ROOT / 'docs/research/runs/2026-12-31-h7-fixed-01'


def digest(obj):
    raw = json.dumps(obj, ensure_ascii=False, sort_keys=True, separators=(',', ':'))
    return hashlib.sha256(raw.encode()).hexdigest()


def aggregate(rows):
    uses = [r['usage'] for r in rows if 'usage' in r]
    result = {k: sum(u[k] for u in uses) for k in
              ('input', 'output', 'reasoning', 'cached', 'writes', 'microUsd')}
    n, read, write = result['input'], result['cached'], result['writes']
    result['ordinary'] = n-read-write
    result['inputTenthsMicroUsd'] = (n-read-write)*20+read+write*25
    result['cacheNetTenthsMicroUsd'] = read*19-write*5
    result['hitPercent'] = round(100*read/n, 2) if n else None
    result['countMs'] = sum(r['ms'] for r in rows if r['kind'] == 'count')
    result['generateMs'] = sum(r['ms'] for r in rows if r['kind'] == 'generate')
    result['connectMs'] = sum(r.get('connectMs', 0) for r in rows)
    return result


def verify(data):
    data = dict(data)
    data.pop('checkedUtc', None)  # local inspect also carries the preflight timestamp
    assert digest(data) == RECEIPTS
    plan = json.loads((RUN/'fixed.json').read_text())
    assert digest(plan) == data['manifest'] == FROZEN
    assert plan['batch'] == data['batch'] == 'openai-h7-fixed-01'
    assert data['runnerSha256'] == hashlib.sha256((ROOT/'agent/tool/h7_fixed_live.dart').read_bytes()).hexdigest()
    assert data['mock'] is False
    rows = data['attempts']
    assert 0 < len(rows) <= 24
    paid = held = 0
    for j, row in enumerate(rows):
        arm = plan['arms'][j//12]
        f = arm['frames'][j%12//2]
        count = j%2 == 0
        assert row['persistent'] is True
        assert row['link'] == ('first' if j % 12 == 0 else 'same')
        assert row['arm'] == arm['id'] and row['frame'] == f['frame']
        assert row['kind'] == ('count' if count else 'generate')
        assert row['sha256'] == f['countSha256' if count else 'generationSha256']
        assert row['state'] == 'ok' or j == len(rows)-1 and row['state']=='stopped'
        if row['state']=='ok':
            assert row['http']==200 and 0 <= row['connectMs'] <= row['ms'] < (15000 if count else 45000)
            if count:
                assert 0 < row['inputTokens'] <= 16384
            else:
                assert row['cache']=='explicit-30m' and row['ttlDetail'] in ('absent','matched')
                assert row['completion']==dict(status='completed',reason='absent',errorPresent=False)
                assert row['proposal'] in ('answer','ask','wait','stop','tool')
                refs = {f'e{i}' for i in range(1, f['frame']+1)}
                for start, end in f['ranges']:
                    refs -= {f'e{i}' for i in range(start, end+1)}
                assert set(row['refs']) <= refs
        if count:
            assert 'usage' not in row
            continue
        assert paid+61440 <= 737280
        if 'usage' not in row:
            assert row['state']=='stopped'
            held=61440
            continue
        u=row['usage']
        n, c, w, m = [u[k] for k in ('input','cached','writes','output')]
        if w is None:
            assert row['state']=='stopped'
            w=n-c
        assert n == rows[j-1]['inputTokens'] and 0 <= c <= c+w <= n
        assert 0 <= u['reasoning'] <= m <= 2048
        fee=((n-c-w)*20+c+w*25+m*100+9)//10
        assert fee == u['microUsd'] <= 61440
        paid+=fee
    assert (paid,held)==(data['spent'],data['held']) and paid+held <= 737280
    if data['complete']:
        assert len(rows)==24 and all(r['state']=='ok' for r in rows) and held==0
        assert sum(r['ms'] for r in rows)<=data['elapsedMs'] < 780000
        for i in range(0, 8, 2):
            assert rows[i]['sha256'] == rows[i+12]['sha256']
            for k in ('input', 'cached', 'writes'):
                assert rows[i+1]['usage'][k] == rows[i+13]['usage'][k]
        full, bounded = (aggregate(group) for group in (rows[:12], rows[12:]))
        assert full['input'] - bounded['input'] == 8110
        assert full['inputTenthsMicroUsd'] - bounded['inputTenthsMicroUsd'] == 63650
        assert full['microUsd'] - bounded['microUsd'] == 2605
        assert paid == 108073
        for arm in ('F0','F1'):
            group=[r for r in rows if r['arm']==arm]
            print(arm,aggregate(group))
            print(arm,'followups',aggregate(group[2:]))
            print(arm,'after change',aggregate(group[8:]))
    else:
        assert data['stopped']
    print('PASS',len(rows),'attempts',paid,'micro-USD, held',held)


if __name__=='__main__':
    if not __debug__:
        raise SystemExit('assertions required')
    verify(json.load(sys.stdin) if sys.argv[1:]==['--stdin'] else
           json.loads(Path(__file__).with_name('receipts.json').read_text()))
