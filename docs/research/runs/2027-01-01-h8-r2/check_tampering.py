"""Mutate every sample of the same branch, plus cross-arm and matrix errors."""
import copy
import verify as v


def reject(groups, fixed):
    try:
        v.check(groups, fixed)
    except (AssertionError, KeyError, IndexError, TypeError, ValueError):
        return 1
    raise AssertionError('invalid observation accepted')


def main():
    old = v.arm(v.HERE, 'before')
    new = v.arm(v.HERE, 'after')
    v.check(old, False)
    v.check(new, True)
    counts = {k: checker.tamper(new[k]) for k, checker in v.CHECKS.items()}
    matrix = 0
    for group in v.CHECKS:
        for data, fixed in [(old, False), (new, True)]:
            rows = data[group]
            matrix += reject({**data, group: rows[:-1]}, fixed)
            matrix += reject({**data, group: rows[:-1] + [rows[0]]}, fixed)
            swap = copy.deepcopy(data)
            swap[group][0] = (old if fixed else new)[group][-1]
            matrix += reject(swap, fixed)
    for group in ('cancel', 'history'):
        bad = copy.deepcopy(new)
        for r in bad[group]:
            for cut in r['cuts']:
                cut['exit'] = 0
        matrix += reject(bad, True)
        matrix += reject({**old, group: old[group] + [new[group][-1]]}, False)
    assert matrix == 22
    print('PASS', counts, 'matrix', matrix, 'rejected', sum(counts.values()) + matrix)


if __name__ == '__main__':
    main()
