"""Mutate memory copies only. Corrupt the same fact on all three repeats."""
import argparse
from collections import Counter
from copy import deepcopy
from pathlib import Path

import ledgerreview
import verify as v


def reject(fn, label):
    try:
        fn()
    except AssertionError:
        return
    raise AssertionError(f'accepted mutation: {label}')


def corrupt(r):
    family = r['id'][0]
    if family == 'A':
        if r.get('hits'):
            r['hits'][0]['digest'] = 'foreign'
        elif r.get('catalog'):
            r['catalog'][0][0] = 92
        else:
            r['leak'] = True
    if family in ('B', 'C'):
        # Retain the total, but falsely claim extra committed cost.
        t = r['prior']['totals']
        t['paid'] += 10
        t['feeLeft'] -= 10
    if family == 'D':
        key = next(k for k in ('epoch', 'generation', 'stored', 'unknown', 'entries') if k in r)
        if key == 'entries':
            r[key].append(dict(at=0, boot='previous'))
        elif key == 'stored':
            r[key] = not r[key]
        else:
            r[key] += 1
    if family in ('E', 'X'):
        o = r['obs']
        if family == 'X':
            r['cuts'][-1]['hook'] = 'r4/other'
        elif 'original' in o:
            o['original'] = o['again'] = dict(released=True, token=True)
        else:
            o['search'] = dict(phase='ready', error='wrong')


def main(folder):
    v.check_plan()
    counts = Counter()
    for fixed in (False, True):
        groups = v.arm(folder, fixed)
        v.verify(groups, fixed)
        # Changing both paid and remaining can preserve conservation. The
        # expected amount must still follow from the authorised input wire.
        cross = groups['cross']
        for row in cross:
            for snap in row['obs'].values():
                if not isinstance(snap, dict) or 'totals' not in snap:
                    continue
                cost = snap['totals']
                cost['paid'] += 10
                cost['feeLeft'] -= 10
                reject(lambda: v.crosscost.verify(cross, fixed), ('balanced charge', row['id']))
                counts['cost'] += 1
                cost['paid'] -= 10
                cost['feeLeft'] += 10
        for name, rows in groups.items():
            for key in v.cases(name, fixed):
                altered = [deepcopy(r) if r['id'] == key else r for r in rows]
                for r in altered:
                    if r['id'] == key:
                        corrupt(r)
                reject(lambda: v.CHECK[name].verify(altered, fixed), key)
                counts[key[0]] += 1
            for change in ('drop', 'duplicate', 'repeat', 'dispatch', 'number'):
                altered = deepcopy(rows)
                if change == 'drop':
                    altered.pop()
                elif change == 'duplicate':
                    altered.append(altered[0])
                elif change == 'repeat':
                    altered[0]['unexpected'] = 1
                elif change == 'dispatch':
                    for r in altered:
                        r['automatic'] = 1
                else:
                    altered[0]['sample'] = True
                reject(lambda: v.coverage(name, altered, fixed), (name, change))
                counts['matrix'] += 1

    review = folder / 'review'
    for version in ('first-', 'middle-', ''):
        rows = v.read(review / (version + 'scope.jsonl'))
        v.scope(rows, version)
        for idx in range(len(rows)):
            altered = deepcopy(rows)
            r = altered[idx]
            if 'mode' in r:
                r['hash'] = 'private-event'
            elif 'at' in r:
                r['head'] = 'other-version'
            else:
                r['rev'] += 1
            reject(lambda: v.scope(altered, version), ('scope', idx))
            counts['scope'] += 1
    for fixed in (False, True):
        probes = [v.read(review / (('' if fixed else 'first-') + name + '.jsonl'))
                  for name in ('ledger', 'boundaries', 'single')]
        ledgerreview.verify(*probes, fixed=fixed)
        for group in probes:
            for row in group:
                if row['cuts']:
                    row['cuts'][0]['exit'] = 0
                    reject(lambda: ledgerreview.verify(*probes, fixed=fixed), 'not a SIGKILL')
                    counts['kill'] += 1
                    row['cuts'][0]['exit'] = -9
    print('PASS', dict(counts), 'rejected', sum(counts.values()))


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--data', type=Path, default=v.HERE)
    main(p.parse_args().data)
