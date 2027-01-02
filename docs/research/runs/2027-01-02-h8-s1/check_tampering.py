"""Change the same field in every round, independently of the file manifest."""
from copy import deepcopy
import sys

import verify


def main():
    if len(sys.argv) != 1:
        raise SystemExit('offline only')
    original, extra = map(verify.lines, verify.archive())
    verify.evaluate(original, extra)
    cases = [
        ('goal', ('units',), 999999),
        ('time', ('activeMs',), 179999),
        ('window', ('calls',), 1),
        ('unknown', ('calls',), 3),
        ('usage', ('work', 'usdMicros', 'unknown'), 0),
        ('usage', ('work', 'inputTokens', 'estimate'), 99),
        ('usage', ('task', 'cacheReadTokens', 'receipt'), None),
        ('literal', ('rows', 0, 'reason'), 'received'),
        ('blind', ('rows', 0, 'wire', 'input', 0, 'content'), 'target 1'),
        ('cuts', ('rows', 1, 'automatic'), 1),
        ('author', ('rows', 3, 'covered'), 101),
        ('autonomy', ('short', 0, 'units'), 1),
        ('independent', ('beforeRestart',), 990000),
        ('progress', ('newEvidence',), 'paused'),
        ('interleave', ('rows', 0, 'fee'), None),
        ('cancel', ('jobs', 'r2'), 'cancelled'),
    ]
    for name, path, value in cases:
        rows, review = deepcopy((original, extra))
        for row in [*rows, *review]:
            if row['id'] == name:
                field = row
                for part in path[:-1]:
                    field = field[part]
                field[path[-1]] = value
        try:
            verify.evaluate(rows, review)
        except ValueError:
            continue
        raise ValueError(f'accepted mutation in {name} {path}')
    print(f'PASS rejected {len(cases)} mutations')


if __name__ == '__main__':
    main()
