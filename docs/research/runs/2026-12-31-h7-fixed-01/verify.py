"""Rebuild both arms from the pinned H7.5 fixture without Dart or a model."""
import hashlib
import json
from pathlib import Path
import runpy
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
H75 = HERE.parent / '2026-12-31-h75'
MANIFEST = 'c9b2fe281002d016a489d9ae2bc9713fb4682b2e78addd5b2ef29d7ef1a0d485'


def sha(data):
    return hashlib.sha256(data).hexdigest()


def encode(obj, canonical=False):
    return json.dumps(obj, ensure_ascii=False, separators=(',', ':'), sort_keys=canonical).encode()


def digest(obj):
    return sha(encode(obj, True))


def verify_frames(plan):
    # Reuse the frozen independent Python reconstruction, never the Dart projection.
    h = runpy.run_path(str(H75 / 'verify.py'))
    key = (100, 20, 'first', 'literal')
    rows = [r for r in h['read'](H75 / 'matrix.jsonl')
            if tuple(r[k] for k in ('chapters', 'turns', 'position', 'probe')) == key]
    h['group'](key, rows)
    probe = h['PROBES']['literal']
    template = h['template'](100, probe)
    pin, text = h['evidence'](probe, 2)
    near = dict(chapter=99, version='v99', start=0, end=2000, source='prose')
    filler = '，'.join(f'客舟第{i}号' for i in range(1, 81)).ljust(2000, '水')
    first, _ = h['observation'](1, pin, text, '陈默', 'search')
    assert dict(plan['fixture']['source'], source='prose') == dict(pin, ref='e1')
    assert plan['fixture']['pinSha256'] == digest(first['observation']['matches'][0])
    assert [a['id'] for a in plan['arms']] == ['F0', 'F1']
    for arm in plan['arms']:
        folded = arm['id'] == 'F1'
        partition = 'novel-h7-fixed-01-' + arm['id'] + '-sol'
        assert arm['partition'] == partition and arm['compress'] is folded
        events, previous, sizes = [], b'', []
        assert len(arm['frames']) == 6
        for i, seal in enumerate(arm['frames'], 1):
            events.append(first if i == 1 else h['observation'](
                i, near, filler, f'客舟第{i}号', 'search')[0])
            ranges = [[2, 3]] if folded and i >= 5 else []
            projected = h['wire'](template, 20, events, ranges, True)
            body = json.loads(projected)
            msgs = body['input']
            marks = [j for j, v in enumerate(msgs) if isinstance(v['content'], list)]
            assert marks == ([1, 2] if i < 3 else [1, 2, 5] if ranges else [1, 2, 4])
            assert json.loads(msgs[2]['content'][0]['text'])['data'] == first
            assert not body['store'] and body['max_output_tokens'] == 2048
            assert body['model'] == 'gpt-6.2-sol' and body['reasoning']['effort'] == 'high'
            count = {k: body[k] for k in ('model', 'input', 'text', 'reasoning', 'truncation')}
            generation = encode(dict(body, prompt_cache_key=partition))
            prefix = encode(dict(model=body['model'], input=msgs[:marks[-1]+1]))[:-2] + b','
            current = projected.encode()
            common = next((k for k, (a, b) in enumerate(zip(previous, current)) if a != b),
                          min(len(previous), len(current)))
            assert current.startswith(prefix)
            assert max(len(generation.decode()), len(encode(count).decode())) <= 16384
            if folded:
                assert len(projected) == rows[0]['rows'][i-1][5]
            assert seal == dict(frame=i, segment=int(bool(ranges)), ranges=ranges, marks=marks,
                                commonBytes=common, markedBytes=len(prefix),
                                projectionUnits=len(projected), generationUnits=len(generation.decode()),
                                generationBytes=len(generation), countSha256=sha(encode(count)),
                                generationSha256=sha(generation), projectionSha256=sha(current)), (arm['id'], i)
            previous = current
            sizes.append(len(generation.decode()))
        print(arm['id'], 'UTF-16', sizes, 'total', sum(sizes))


def verify_budget(plan):
    assert plan['mode'] == 'offline-preflight' and plan['authorized'] is False
    assert plan['batch'] == 'openai-h7-fixed-01' and plan['base'] == '1ecda80'
    assert plan['maxTools'] == plan['maxChildren'] == plan['retries'] == plan['countMicroUsd'] == 0
    assert not any((plan['fallback'], plan['writesToWork'], plan['cache']['prewarm']))
    assert plan['ratesTenthsMicroUsd'] == dict(input=20, cached=1, cacheWrite=25, output=100)
    assert plan['inputPerCall'] == plan['localUtf16Limit'] == 16384 and plan['outputPerCall'] == 2048
    reserve = (16384 * 25 + 2048 * 100 + 9) // 10
    assert plan['reserveMicroUsd'] == reserve == 61440
    assert plan['armMicroUsd'] == 6 * reserve == 368640
    assert plan['maxCounts'] == plan['maxGenerations'] == 12
    assert plan['maxMicroUsd'] == 12 * reserve == 737280
    assert (plan['countSeconds'], plan['generationSeconds'], plan['batchSeconds']) == (15, 45, 780)


def verify_mock(plan, mock):
    attempts, total = [], 0
    for arm in plan['arms']:
        for frame in arm['frames']:
            start = frame['frame'] == 1
            cached, writes = (0, 500) if start else (500, 50)
            fee = ((600 - cached - writes) * 20 + cached + writes * 25 + 100 * 100 + 9) // 10
            usage = dict(input=600, output=100, cached=cached, writes=writes, reasoning=20, microUsd=fee)
            header = dict(arm=arm['id'], frame=frame['frame'], state='ok')
            attempts.append(dict(header, kind='count', sha256=frame['countSha256'], inputTokens=600))
            attempts.append(dict(header, kind='generate', sha256=frame['generationSha256'],
                                 usage=usage, proposal='answer'))
            total += fee
    expected = dict(batch=plan['batch'], manifest=MANIFEST, mock=True, networkRequests=0,
                    actualMicroUsd=0, counts=12, generations=12, simulatedMicroUsd=total,
                    heldMicroUsd=0, complete=True, stopped=None, attempts=attempts)
    assert digest(mock) == digest(expected) and total == 17650


def main():
    if not __debug__ or sys.argv[1:] not in ([], ['--stdin']):
        raise SystemExit('use python3 -B verify.py [--stdin] with assertions enabled')
    plan = json.loads((HERE / 'fixed.json').read_text())
    assert digest(plan) == MANIFEST
    for path, expected in plan['sources'].items():
        assert sha((ROOT / path).read_bytes()) == expected, path
    verify_budget(plan)
    verify_frames(plan)
    verify_mock(plan, json.loads((HERE / 'mock.json').read_text()))
    if sys.argv[1:]:
        fresh = json.load(sys.stdin)
        if 'mock' in fresh:
            verify_mock(plan, fresh)
        else:
            assert digest(fresh) == MANIFEST
    print('PASS 12 pairs, ceiling 737280 micro-USD, mock 17650, real 0, manifest', MANIFEST)


if __name__ == '__main__':
    main()
