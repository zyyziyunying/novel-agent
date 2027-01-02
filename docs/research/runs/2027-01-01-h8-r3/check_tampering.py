"""Negative checks use in-memory copies only, including synchronized mutations."""
import argparse
from copy import deepcopy
from pathlib import Path

import publicationcheck
import supplementcheck
import verify


def reject(fn, *args):
    try:
        fn(*args)
    except AssertionError:
        return
    raise AssertionError('accepted invalid evidence')


def check(folder):
    groups = verify.arm(folder, True)
    before = verify.arm(folder, False)
    verify.verify(before, False)
    verify.verify(groups, True)
    counts = {g: mod.negative(groups[g]) for g, mod in verify.GROUPS.items()}
    matrix = 0
    for name, rows in groups.items():
        for bad in (rows[:-1], rows + [rows[0]], [rows[1], *rows[1:]], before[name]):
            reject(verify.matrix, {**groups, name: bad}, True)
            matrix += 1
        reject(verify.matrix, {**before, name: rows}, False)
        matrix += 1
        for field, change in (('sample', False), ('automatic', 1), ('id', 'X09')):
            row = dict(rows[0], **{field: change})
            reject(verify.matrix, {**groups, name: [row, *rows[1:]]}, True)
            matrix += 1
    for hook in verify.PLAN['afterOnly'].values():
        modified = deepcopy(groups)
        for row in sum(modified.values(), []):
            for cut in row['cuts']:
                if cut['hook'] == hook:
                    cut['hook'] = 'wrong boundary'
        reject(verify.matrix, modified, True)
        matrix += 1
    counts['matrix'] = matrix
    rows = verify.read(folder / 'review/final-supplement.jsonl')
    supplementcheck.verify(rows, True)
    for index in range(len(rows)):
        for field in ('cuts', 'again'):
            changed = deepcopy(rows)
            changed[index][field] = None
            reject(supplementcheck.verify, changed, True)
    counts['supplement'] = len(rows) * 2
    counts['publication'] = publicationcheck.negative(verify.read(folder / 'review/final-publication.jsonl'))
    print('PASS', counts, 'rejected', sum(counts.values()))


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--data', type=Path, default=verify.HERE)
    check(parser.parse_args().data)
