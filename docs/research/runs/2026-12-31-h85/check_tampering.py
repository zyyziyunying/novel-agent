"""Prove that a missing prefix, a timing outlier group or a false exit fails."""
from copy import deepcopy

import verify as v


def reject(check):
    try:
        check()
    except AssertionError:
        return
    raise AssertionError('bad evidence accepted')


def change(obj, path, value):
    for key in path[:-1]:
        obj = obj[key]
    assert v.encode(obj[path[-1]]) != v.encode(value)
    obj[path[-1]] = value


def trajectories(name, index, original):
    plan = v.PLAN['matrix']
    rows = v.read(v.HERE / (name + '.jsonl'))
    frozen = v.read(original / 'matrix.jsonl')

    def check(sample):
        v.matrix.index_rows(sample, frozen, index, plan, v.encode)

    check(rows)
    reject(lambda: check(rows[:-1]))
    reject(lambda: check([rows[1], *rows[1:]]))
    keys = [i for i, r in enumerate(rows)
            if (r['chapters'], r['profile'], r.get('turns'), r.get('cap'), r.get('compress', True))
            == (100, 'distinct', 80, 8192, True)]
    assert len(keys) == 3
    patches = [
        (('delivered',), 80), (('total',), 0), (('result',), 'complete'),
        (('peak',), 0), (('proof',), 'foreign'), (('last', 'response'), {'kind': 'answer'}),
        (('frames', -1, 0), 8192), (('frames', 0, index), -1),
    ]
    if index == 9:
        patches.extend([(('reread', 'attempts'), 1), (('sources',), 'bad')])
    for path, value in patches:
        altered = list(rows)
        for i in keys:
            altered[i] = deepcopy(rows[i])
            change(altered[i]['direct'], path, value)
        reject(lambda: check(altered))
    altered = deepcopy(rows)
    for i in keys[1:]:
        for frame in altered[i]['direct']['frames']:
            frame[index] = 10001
    reject(lambda: check(altered))
    return len(patches) + 3


def main():
    a, b, exits, functional = [v.read(v.HERE / (name + '.jsonl'))
                               for name in ['repeat7', 'repeat8', 'exit', 'functional']]
    v.compatibility(a, b)
    v.shutdown(exits, functional)
    controls = [
        (0, ('attempts',), 9), (0, ('undo',), False), (0, ('cited', 0, 'ref'), 'lead/e1-1'),
        (0, ('decisions', 1, 'args', 'query'), '船夫'), (0, ('body',), '越界'),
        (1, ('reason',), None), (1, ('revision',), 1), (1, ('result',), 'done'),
        (1, ('responses', 1, 'args', 'query'), '船夫'), (1, ('decisions',), []),
        (1, ('budget', 'unknown'), 1), (1, ('budget', 'paid'), 0),
        (0, ('ranges',), []), (0, ('wire', 3, 'view'), 'forged'),
        (0, ('events', 3, 'data', 'observation', 'matches', 0, 'digest'), 'forged'),
        (1, ('wire', 0, 'normalized'), 0), (1, ('events', -1, 'kind'), 'settle'),
        (1, ('events', 4, 'data', 'charge'), 1), (1, ('wire', 1, 'time'), 10000),
    ]
    for arm, path, value in controls:
        pair = deepcopy([a, b])
        change(pair[arm][0], path, value)
        reject(lambda: v.compatibility(*pair))
    patches = [
        (('enabled',), True), (('drafts',), 1), (('automatic',), 1),
        (('revision',), 1), (('lost', 'blocked'), None), (('before', 'unknownCost'), 0),
        (('after', 'feeLeft'), 245760), (('audit', 'balance', 'unknownCost'), 0),
        (('audit', 'input'), 0), (('audit', 'charge'), 0), (('audit', 'sent'), False),
        (('legacy', 'format'), 8), (('legacy', 'rejectedTicket'), False),
        (('legacy', 'calls'), 0), (('unchanged',), False),
    ]
    patches.extend((('blocked', key), 'allowed') for key in exits[0]['blocked'])
    for path, value in patches:
        copy = deepcopy(exits)
        change(copy[0], path, value)
        reject(lambda: v.shutdown(copy, functional))
    # A forged release copied into all three ledger summaries must still
    # disagree with the independently verified H8.4 transport-loss fixture.
    copy = deepcopy(exits)
    for obj in [copy[0]['before'], copy[0]['after'], copy[0]['audit']['balance']]:
        obj.update(unknown=0, unknownCost=0, feeLeft=245760)
    reject(lambda: v.shutdown(copy, functional))
    results = dict(baseline=trajectories('baseline', 6, v.H81.HERE),
                   projection=trajectories('projection', 9, v.H82.HERE),
                   repeat=len(controls), exit=len(patches) + 1)
    print('PASS', results, sum(results.values()), 'rejections')


if __name__ == '__main__':
    main()
