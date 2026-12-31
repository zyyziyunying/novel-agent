"""Independently reconstruct H7.2 synthetic messages, byte boundaries and gates."""
import hashlib
import json
import math
import os
import sys
from collections import defaultdict
from functools import lru_cache
from pathlib import Path

HERE = Path(__file__).resolve().parent
TEMPLATE = json.loads((HERE / 'template.json').read_text())
SCALES = [(100, 5), (100, 20), (100, 80), (500, 20), (1000, 20), (1000, 80)]
ARMS = [('firstThree', 1000000, False), ('spaced', 1000000, False)] + [
    ('spaced', cap, switch) for cap in (8192, 16384, 32768) for switch in (False, True)]
RULE = 'closed-reads-1'
GAP = '仅覆盖已读范围，未读到不能证明不存在'


def encode(x, sort=False):
    return json.dumps(x, ensure_ascii=False, sort_keys=sort, separators=(',', ':'))


def sha(b):
    return hashlib.sha256(b).hexdigest()


def size(b):
    return len(b.decode().encode('utf-16-le')) // 2


def read(path):
    with path.open() as f:
        for line in f:
            yield json.loads(line)


FROZEN = {(r['chapters'], r['turns'], r['turn']): r['sha256']
          for r in read(HERE.parent / '2026-12-31-h71/rounds.jsonl') if r['sample'] == 0}


def user(**fields):
    return dict(role='user', content=encode(fields, sort=True))


def pin(i):
    return dict(chapter=i, version=f'v{i}', start=0, end=2000)


@lru_cache(None)
def fixture(n):
    task = json.loads(TEMPLATE['input'][1]['content'])['task']
    task.update(until=n, catalog=[pin(i) for i in range(n-1, n-9, -1)])
    task['selection'].update(chapter=f'c{n}', version=f'v{n}')
    quote = '，'.join(f'客舟第{i}号' for i in range(1, 81)).ljust(2000, '水')
    other = f'渡口第{n-2}日，船灯次第亮起。'.ljust(2000, '水')
    scanned = [dict(pin(i), source='prose', units=2000, returned=units,
                    digest=sha(encode(t).encode()))
               for i, units, t in [(n-1, 2000, quote), (n-2, 0, other)]]
    events = []
    for i in range(1, 81):
        hit = dict(pin(n-1), source='prose', quote=quote, ref=f'e{i}')
        events.append(dict(decision=dict(kind='tool', name='search', args=dict(query=f'客舟第{i}号')),
                           observation=dict(scanned=scanned, matches=[hit], truncated=True, gap=GAP)))
    return user(task=task), scanned, events


def make(n, turns, cursor, folded, policy):
    task, scans, events = fixture(n)
    history = events[folded:cursor]
    if folded:
        assert folded <= cursor-2
        nav = dict(rule=RULE, first=1, last=folded, tool='search',
                   scanned=scans, truncated=True, gap=GAP)
        history.insert(0, dict(navigationOnly=nav))
    tail = user(remaining=dict(tools=turns-cursor, decisions=turns-cursor+1,
                               readUnitsPerQuery=4096, time=10000-cursor))
    messages = [TEMPLATE['input'][0], task]
    messages.extend(user(event=i, data=e) for i, e in enumerate(history))
    messages.append(tail)
    body = dict(TEMPLATE, input=messages)
    plain = sha(encode(body).encode())
    if not folded:
        assert plain == FROZEN[n, turns, cursor], (n, turns, cursor)
    marks = [1]
    for pos in ([1, 2, 3] if policy == 'firstThree' else [1, 3, 7]):
        if pos <= cursor-folded:
            marks.append(1 + int(bool(folded)) + pos)
    for j in marks:
        part = dict(type='input_text', text=messages[j]['content'],
                    prompt_cache_breakpoint=dict(mode='explicit'))
        messages[j] = dict(role='user', content=[part])
    body.update(prompt_cache_options=dict(mode='explicit'))

    def prefix(last):
        return len(encode(dict(model=body['model'], input=messages[:last+1])).encode())-1

    return (encode(body).encode(), plain, marks, prefix(1), prefix(marks[-1]),
            prefix(len(messages)-2))


def check_group(key, rows):
    n, turns, policy, cap, enabled = key
    previous, stable, segment, folded, balance = b'', 0, 0, 0, 20000000
    assert 1 <= len(rows) <= turns
    for i, row in enumerate(rows, 1):
        assert row['cursor'] == i and row['appended'] == 0
        assert row['rule'] == RULE and row['balanceBefore'] == balance
        assert row['requiredCount'] == 1 and not row['lostRefs']
        assert row['priorStableBytes'] == stable
        plan = make(n, turns, i, folded, policy)
        before = size(plan[0])
        assert row['before'] == before and row['beforeBytes'] == len(plan[0])
        attempt = enabled and before * 5 >= cap * 4
        replace = attempt and i-2 > folded
        if replace:
            folded = i-2
            segment += 1
            plan = make(n, turns, i, folded, policy)
            assert size(plan[0]) < before
        body, plain, marks, task, marked, next_stable = plan
        units = size(body)
        assert row['ranges'] == ([[1, folded]] if folded else [])
        assert row['attempted'] is attempt and row['replaced'] is replace
        assert row['segment'] == segment and row['targetMet'] is (units*5 <= 3*cap)
        assert row['marks'] == marks and row['markedBytes'] == marked
        assert row['units'] == units and row['bytes'] == len(body)
        assert row['unmarkedSha256'] == plain and row['wireSha256'] == sha(body)
        common = len(os.path.commonprefix([previous, body]))
        assert row['taskBytes'] == task and row['commonBytes'] == common
        if previous:
            assert common >= (task if replace else stable)
        stop = units > cap
        assert row['stopped'] is stop and row['simulated'] is not stop
        if stop:
            assert i == len(rows)
        balance -= units
        previous, stable = body, next_stable
    assert len(rows) == turns or rows[-1]['stopped']
    warm = sorted(us for row in rows for us in row['buildUs'][1:])
    assert len(warm) == 2*len(rows)
    p95 = warm[math.ceil(.95*len(warm))-1]
    assert p95 <= 10000, (key, p95)
    sent = [row for row in rows if row['simulated']]
    total = sum(row['units'] for row in sent)
    print(*key, len(sent), segment, total, max(row['units'] for row in sent),
          max(row['commonBytes'] for row in sent), max(row['markedBytes'] for row in sent),
          p95, file=sys.stderr)
    return total


def collect(path):
    groups = defaultdict(list)
    for r in read(path):
        key = tuple(r[k] for k in ('chapters', 'turns', 'policy', 'limit', 'compression'))
        groups[key].append(r)
    assert set(groups) == {size + arm for size in SCALES for arm in ARMS}
    for key, rows in groups.items():
        if 'sample' in rows[0]:
            assert len(rows) % 3 == 0
            n = len(rows)//3
            compact = []
            for i in range(n):
                copies = rows[i::n]
                assert [c.pop('sample') for c in copies] == [0, 1, 2]
                times = [c.pop('buildUs') for c in copies]
                assert copies[0] == copies[1] == copies[2], (key, i)
                compact.append(dict(copies[0], buildUs=times))
            groups[key] = compact
        for r in groups[key]:
            assert len(r['buildUs']) == 3 and all(type(t) is int and t >= 0 for t in r['buildUs'])
    return groups


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) > 2:
        raise SystemExit('python3 -B verify.py [raw.jsonl]')
    groups = collect(Path(sys.argv[1]) if len(sys.argv) == 2 else HERE/'rounds.jsonl')
    totals = {key: check_group(key, rows) for key, rows in groups.items()}
    for scale in SCALES:
        for cap in [8192, 16384, 32768]:
            key = scale + ('spaced', cap, True)
            rows = groups[key]
            if cap == 8192:
                assert len(rows) == 2 and rows[-1]['stopped']
            else:
                assert not rows[-1]['stopped']
                if scale[1] >= 20:
                    assert rows[-1]['segment'] >= 2
                    assert totals[key] < totals[scale + ('spaced', 1000000, False)]
    if len(sys.argv) == 2:
        for rows in groups.values():
            for row in rows:
                print(encode(row))
    print('PASS', 3*sum(map(len, groups.values())), file=sys.stderr)
