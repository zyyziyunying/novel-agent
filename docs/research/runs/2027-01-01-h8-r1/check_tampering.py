"""Check synchronized mutations and invalid pre/post comparisons in memory only."""
from copy import deepcopy
import verify as v


def reject(check, *args):
    try:
        check(*args)
    except (AssertionError, KeyError, IndexError, TypeError, ValueError):
        return 1
    raise AssertionError('invalid evidence accepted')


def main():
    before, after = [{g: v.read(v.HERE, arm, g) for g in v.GROUPS} for arm in v.PLAN['arms']]
    v.matrix(before, False)
    v.matrix(after, True)
    counts = {g: checker.tamper(after[g]) for g, checker in v.GROUPS.items()}
    count = 0
    for group in v.GROUPS:
        count += reject(v.matrix, {**after, group: before[group]}, True)
        count += reject(v.matrix, {**before, group: after[group]}, False)
        rows = after[group]
        count += reject(v.matrix, {**after, group: rows[:-1]}, True)
        count += reject(v.matrix, {**after, group: [*rows[:-1], rows[0]]}, True)
    for group in ('answers', 'reserves'):
        bad = deepcopy(before)
        for row in bad[group]:
            row['cuts'][0]['exit'] = 0
        count += reject(v.matrix, bad, False)
    import history
    import edges
    for group, check in [('sibling', v.sibling), ('history', history.verify), ('edges', edges.verify)]:
        for fixed, arm in enumerate(v.PLAN['arms']):
            rows = v.read(v.HERE, arm, group)
            check(rows, bool(fixed))
            count += reject(check, rows, not fixed)
            count += reject(check, [], bool(fixed))
    assert count == 26
    print('PASS', counts, 'comparison and cross-checks', count, 'total', sum(counts.values()) + count)


if __name__ == '__main__':
    main()
