"""H8.5 cross-checks on the same prefix, pathway and input ceiling."""
import itertools
from collections import Counter, defaultdict
from statistics import median


def timing(values):
    ordered = sorted(values)
    assert all(type(v) is int and v >= 0 for v in ordered)
    return [len(ordered), median(ordered), ordered[(95 * len(ordered) - 1) // 100], ordered[-1]]


def full(base, key):
    chapters, profile, turns, lane = key
    split = lane == 'split'
    template = base.template(chapters, split)
    inputs = list(base.probes(chapters, profile))
    tape = base.tape(chapters, inputs, split)
    events = [e for e, _, _ in itertools.islice(tape, turns)]
    return [base.units(base.wire(template, events[:i], [], turns)[0]) for i in range(1, turns + 1)]


def stable(row, index):
    """Drop timing fields only, including the separate locator observations."""
    if index == 6 and 'cap' not in row:
        assert len(row['probes']) == 80
        return dict(row, probes=[p[0] for p in row['probes']])
    result = dict(row)
    if 'probeUs' in result:
        assert len(result.pop('probeUs')) == 80
    for lane in ['direct', 'split']:
        entry = row[lane]
        frames = entry['frames']
        assert all(len(f) == (8 if index == 6 else 13) and
                   all(type(value) is int and value >= 0 for value in f) for f in frames)
        result[lane] = dict(entry, frames=[f[:index] for f in frames])
    return result


def index_rows(rows, frozen, index, plan, encode):
    assert len(rows) == len(frozen) == (234 if index == 6 else 108)
    # Pin complete proofs, source digests, rejection units, and all non-time
    # fields before reducing the 3 repetitions to a single scored key.
    groups = defaultdict(list)
    for row, old in zip(rows, frozen):
        assert encode(stable(row, index)) == encode(stable(old, index)), 'frozen prefix mismatch'
        if 'cap' not in row or not row.get('compress', True):
            continue
        for lane in plan['paths']:
            key = (row['chapters'], row['profile'], row['turns'], lane, row['cap'])
            assert row['sample'] == len(groups[key])
            groups[key].append(row[lane])
    assert len(groups) == 72
    clocks = {}
    for k, batch in groups.items():
        assert len(batch) == 3
        clocks[k] = timing([f[index] for entry in batch[1:] for f in entry['frames']])[2]
        assert clocks[k] <= plan['maxWarmP95Us'], (k, clocks[k])
    return {k: v[0] for k, v in groups.items()}, max(clocks.values())


def check(plan, base, old, new, frozen_old, frozen_new, encode, detail=False):
    before, p7 = index_rows(old, frozen_old, 6, plan, encode)
    after, p8 = index_rows(new, frozen_new, 9, plan, encode)
    assert before.keys() == after.keys()
    by_path, original, current, changed = Counter(), Counter(), Counter(), Counter()
    full_sizes, reductions, new80, stops, repeats = {}, [], [], [], {}
    for k, b in sorted(after.items()):
        n, profile, turns, lane, cap = k
        a = before[k]
        if k[:-1] not in full_sizes:
            full_sizes[k[:-1]] = full(base, k[:-1])
        sizes = full_sizes[k[:-1]]
        assert b['delivered'] >= a['delivered']
        assert b['reread'] == dict(attempts=0, units=0, readUs=0)
        for side, row, group in [('h7', a, original), ('h8', b, current)]:
            sent = row['delivered']
            frames = row['frames']
            assert len(frames) == sent + int(sent != turns)
            assert row['peak'] == max(f[0] for f in frames[:sent]) <= cap
            assert row['total'] == sum(f[0] for f in frames[:sent])
            if row['result'] == 'complete':
                assert sent == turns
                by_path[side, lane] += 1
                group[cap] += 1
            else:
                assert row['result'] == 'inputLimit' and frames[-1][0] > cap
                assert row['last']['response'] is None
        if a['result'] == 'complete':
            assert b['result'] == 'complete' and b['total'] <= a['total']
            changed['saved' if b['total'] < a['total'] else 'unchanged'] += 1
        elif b['result'] == 'complete':
            changed['new'] += 1
            if turns == 80 and cap == 16384:
                assert b['total'] <= plan['maxInputNew80At16384']
                new80.append(b['total'])
        else:
            assert cap == 8192
            stops.append([n, profile, turns, lane, b['delivered'] + 1, b['frames'][-1][0]])
            changed['later' if b['delivered'] > a['delivered'] else 'sameStop'] += 1
        if cap == 16384:
            if profile == 'repeat' and lane == 'direct' and turns == 80:
                assert b['total'] <= plan['maxRepeatDirect80At16384'][plan['chapters'].index(n)]
                repeats[n] = b['total']
            if profile == 'distinct' and turns == 20:
                assert b['total'] * 100 <= sum(sizes) * plan['maxDistinct20PercentOfMarkedFullAt16384']
                reductions.append(round(100 * (1 - b['total'] / sum(sizes)), 2))
        if detail:
            common = a['delivered']
            print('trajectory', *k, a['delivered'], '->', b['delivered'],
                  'same prefix', common, a['total'], sum(f[0] for f in b['frames'][:common]),
                  'candidate peak/used', b['peak'], b['total'], 'full sizes only', sum(sizes))
    assert [original[c] for c in plan['caps']] == plan['expectedOld']
    assert [current[c] for c in plan['caps']] == plan['minNew']
    assert len(new80) == 10 and len(stops) == 12 and len(reductions) == 4
    return dict(old=[original[c] for c in plan['caps']], new=[current[c] for c in plan['caps']],
                byPath={s: [by_path[s, lane] for lane in plan['paths']] for s in ['h7', 'h8']},
                changes=dict(changed), stops=stops, maxWarmP95Us=[p7, p8], repeat80=repeats,
                maxNew80=max(new80), distinct20SavedPct=reductions)
