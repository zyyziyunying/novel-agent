"""Independent checks on redacted SIGKILL rows. Only synthetic text is used."""
import hashlib
import json
import math
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
POINTS = """controlRun control beforeReserve reserve inFlight event/settle
journal/settle reported received consumed waiting draft correctBefore
correctAfter acceptBefore acceptDuring acceptAfter""".split()


def digest(value):
    compact = json.dumps(value, sort_keys=True, ensure_ascii=False, separators=(',', ':'))
    return hashlib.sha256(compact.encode()).hexdigest()


def proof():
    quote = '两短一长，只有哥哥这么敲门。'
    source = dict(id='c1', chapter=1, version='version-3', source='prose',
                  start=0, end=len(quote), digest=digest(quote))
    use = dict(run='r1', adopt=True, reason='保留动静')
    report = dict(run='r1', text='我注意到敲门声。', sources=[], use=use)
    text = '🌙门外响起两短一长。她没有动。'.encode('utf-16-le')
    saved = (text[:4] + '她等着。'.encode('utf-16-le') + text[22:]).decode('utf-16-le')
    return digest([[dict(source, ref='lead/e1-1')], [report], [source], saved])


def verify(path):
    rows = list(map(json.loads, path.read_text().splitlines()))
    assert [r['point'] for r in rows] == POINTS
    durations = []
    for r in rows:
        point = r['point']
        assert type(r['reopenUs']) is int and r['reopenUs'] > 0
        if point != 'controlRun':
            durations.append(r['reopenUs'])
        pending = point in ('inFlight', 'event/settle')
        assert r['ahead'] == int(point in ('journal/settle', 'consumed', 'draft'))
        assert r['held'] == (5473 + 2048 if pending or point == 'reserve' else 0)
        revision = 7
        if point in ('acceptBefore', 'acceptDuring'):
            revision = 8
        if point in ('acceptAfter', 'controlRun'):
            revision = 9
        assert r['revision'] == revision
        if pending:
            assert (r['phase'], r['result'], r['calls']) == ('unknown', 'blocked', 1)
            continue
        assert r['calls'] == 6
        terminal = point in ('draft', 'controlRun') or point.startswith(('correct', 'accept'))
        assert r['phase'] == ('done' if terminal else 'waiting' if point == 'waiting' else 'ready')
        if point == 'correctAfter':
            assert r['result'] == 'superseded' and 'revisionAfter' not in r
            continue
        assert (r['result'], r['revisionAfter']) == ('done', 9)
        assert r['evidence'] == proof() and r['refs'] == ['lead/e1-1']
        assert r['jobs'] == {'r1': 'consumed'} and r['used'] == ['r1']
        assert r['budget'] == rows[0]['budget']
        assert r['budget'] == dict(requests=10-6, tools=12-3, input=1000000-34341,
                                   output=200000-573, held=0, unknown=0)
    durations.sort()
    print('SIGKILL n, p50/p95/max us', len(durations),
          *[durations[math.ceil(len(durations)*p)-1] for p in (.5, .95, 1)])
    print('PASS 1 baseline, 13 equivalent, 2 blocked, 1 superseded')


if __name__ == '__main__':
    if not __debug__:
        raise RuntimeError('assertions required')
    verify(Path(sys.argv[1]) if len(sys.argv) > 1 else HERE / 'restart.jsonl')
