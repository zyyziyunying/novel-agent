"""Rebuild the visible synthetic corpus independently. No Dart, SQL or network."""
import hashlib
import json
import math
import sys
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
CASES = {c['id']: c for c in json.loads((HERE / 'cases.json').read_text())}
ROWS = [json.loads(line) for line in Path(sys.argv[1] if len(sys.argv) > 1 else
                                          HERE / 'rows.jsonl').read_text().splitlines()]
NAME = '陈默这个名字，林舟只听船夫提过。'
ALIAS = '阿澄留下一枚蓝印，约在西桥。'


def encode(value):
    return json.dumps(value, ensure_ascii=False, separators=(',', ':'))


def length(text):
    return len(text.encode('utf-16-le')) // 2


def body(n, count=101):
    assert 1 <= n < count and n not in (1, 12)
    if n == 2:
        return ('潮' * 255 + NAME).ljust(382, '浪') + '🌊' + '雨' * 6000
    if 3 <= n <= 10:
        return f'蓝印只是一种花纹，第{n}幅。陈默是画上同名的陌生人。'
    if n == 42:
        return ALIAS
    if n == 64:
        return '陈澄用过的旧伞上也有蓝印。'
    if n == 96:
        return '船票编号为青鹭。'
    if n == count - 1:
        return '，'.join(f'客舟第{i}号' for i in range(1, 81)).ljust(2000, '水')
    return f'渡口第{n}日，船灯次第亮起。'.ljust(2000, '水')


def facts(who):
    def fact(subject, prop, value):
        return encode(dict(subject=subject, property=prop, value=value, observer=who))
    if who == '林舟':
        return {2: fact('陈默', '姓名', '只听说过名字')}
    assert who == '小禾'
    return {**{n: fact(f'渡口第{n}日', '见闻', '船灯亮起') for n in range(86, 69, -1)},
            42: fact('阿澄', '见闻', '约在西桥')}


def ground(c, mode):
    legacy = mode == 'h5'
    if c['id'] == 'observer':
        return [], [], 'denied'
    if c.get('memory'):
        sources = facts(c['observer'])
        if legacy:
            sources = dict(list(sources.items())[:16])
    else:
        scope = [100, 99] if legacy else range(93 if mode.startswith('near') else 1, 101)
        sources = {n: body(n) for n in scope if n not in (1, 12)}
    matches = [n for n, text in sources.items() if c['text'] in text]
    if mode in ('rank', 'nearRank'):
        def key(n):
            text = sources[n]
            subject = c.get('subject')
            return (subject is None or subject not in text,
                    subject != '陈澄' or '阿澄' not in text,
                    c.get('property', '—') not in text,
                    c.get('version') != f'v{n}', n)
        matches.sort(key=key)
    status = 'budget' if legacy and not c.get('memory') else 'ok' if matches else 'noMatch'
    return sources, matches, status


def check_hit(hit, c, mode, sources):
    n = hit['chapter']
    quote = hit['quote']
    expected = sources[n]
    if c.get('memory'):
        assert hit['source'] == 'fact'
        a, evidence = (255, NAME) if n == 2 else (0, ALIAS)
        if mode != 'h5':
            assert hit['version'] == f"v{n}/{hit['digest']}"
    else:
        assert hit['source'] == 'prose' and hit['version'] == f'v{n}'
        # Every match in this fixture starts in block zero, including 陈 at 255.
        if mode != 'h5':
            expected = expected[:383]
        a, evidence = 0, expected
    assert hit['anchor'] == [n, f'v{n}', a, evidence]
    assert body(n)[a:a + len(evidence)] == evidence
    assert quote == expected and (hit['start'], hit['end']) == (0, length(expected))
    assert hit['digest'] == hashlib.sha256(encode(quote).encode()).hexdigest()


def covers(hit, gold):
    n, version, start, text = hit['anchor']
    i, v, at, line = gold
    return n == i and v == version and start <= at and text.startswith(line, at - start)


def pct(xs, q):
    return sorted(xs)[math.ceil(len(xs) * q) - 1]


def stats(xs):
    return [len(xs), pct(xs, .5), pct(xs, .95), max(xs)]


def verify():
    assert len(ROWS) == 97 and len(CASES) == 11
    rows = {(r['id'], r['mode'], r['noise']): r for r in ROWS if 'id' in r}
    totals = defaultdict(lambda: [0, 0, 0, 0])
    times = defaultdict(list)
    pairs = 0
    for cid, c in CASES.items():
        for n, version, start, text in c['gold']:
            assert version == f'v{n}' and body(n).startswith(text, start)
        for mode in ['h5', 'scan', 'rank'] + ([] if c.get('memory') else ['nearScan', 'nearRank']):
            sources, matches, status = ground(c, mode)
            old = mode == 'h5'
            clean = rows[cid, mode, False]
            noisy = rows[cid, mode, True]
            for row in (clean, noisy):
                view, hits = row['view'], row['hits']
                assert len(row['us']) == 4 and all(len(t) == 2 and min(t) >= 0 for t in row['us'])
                assert view['status'] == status, (cid, mode, view)
                assert [h['chapter'] for h in hits] == matches[:5]
                if old:
                    assert view['scanned'] == list(sources)
                else:
                    assert view['scanned'] == (sum(map(length, sources.values())) if sources else 0)
                    assert view['more'] == (len(matches) > 5)
                    assert view['locations'] == [{k: h[k] for k in
                        ('chapter', 'version', 'start', 'end', 'source')} for h in hits]
                    assert length(encode(view['locations'])) <= 2048
                for h in hits:
                    check_hit(h, c, mode, sources)
                assert sum(length(h['quote']) for h in hits) <= 4096
                decision = all(any(s in h['quote'] for h in hits) for s in c['support'])
                assert row['affirm'] == decision
                ranks = [next((i for i, h in enumerate(hits, 1) if covers(h, g)), None)
                         for g in c['gold']]
                assert decision == (bool(ranks) and all(ranks)), (cid, mode, ranks)
                if mode == 'rank':
                    assert all(ranks)
            if old:
                # Legacy H5 node/event identifiers change with private siblings.
                assert clean['view'] == noisy['view']
                assert [{**h, 'version': None} for h in clean['hits']] == [
                    {**h, 'version': None} for h in noisy['hits']]
            else:
                assert {k: clean[k] for k in ('view','hits','affirm')} == {
                    k: noisy[k] for k in ('view','hits','affirm')}
                pairs += 1
            group = 'memory' if c.get('memory') else 'near' if cid in ('near', 'ticket') else 'far'
            if not ranks:
                continue
            name = group + '/' + mode
            units = sum(length(h['quote']) for h in clean['hits'])
            totals[name] = [x+y for x,y in zip(totals[name],
                [len(ranks), sum(map(bool, ranks)), len(clean['hits']), units])]
            for i, (locate, read) in enumerate(clean['us']):
                times[mode, 'first' if i == 0 else 'repeat'].append(locate + read)
            print(cid, mode, ranks, units)
    assert pairs == 36
    for k,v in sorted(totals.items()):
        print(k, 'gold, covered, versions checked, units', v)
    for k,v in sorted(times.items()):
        print(k, 'n, p50/p95/max us', stats(v))
    for r, end in zip(ROWS[-3:], [100, 500, 1000]):
        assert r['end'] == end and len(r['us']) == 6 and min(r['us']) > 0
        assert r['view']['scanned'] == sum(length(body(i, 1001)) for i in range(2, end+1) if i != 12)
        assert r['view']['locations'] == rows['two','rank',False]['view']['locations']
        print(end, 'first us', r['us'][0], 'repeat', stats(r['us'][1:]))
    print('PASS', len(ROWS), 'rows,', pairs, 'identical H7.3 pairs')


if __name__ == '__main__':
    if not __debug__:
        raise RuntimeError('assertions required')
    verify()
