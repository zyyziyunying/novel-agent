"""Negative controls independent of the archive checksums."""
from copy import deepcopy
import sys

import verify


def main():
    if len(sys.argv) != 1:
        raise SystemExit('offline only')
    records = [verify.rows((verify.HERE / name).read_bytes())
               for name in ['results.jsonl', 'supplement.jsonl']]
    verify.validate(*records)
    cases = [
        ('owner', ('active', 1), 'opened'),
        ('owner', ('released', 0), 'checkpoint_busy'),
        ('pages', ('calls',), 2),
        ('epochs', ('jobs', 'r1'), 'received'),
        ('scans', ('rows', 3, 'accepted'), True),
        ('scans', ('rows', 7, 'accepted'), False),
        ('lifecycle', ('rows', 1, 'valid'), True),
        ('lifecycle', ('rows', 6, 'accepted'), False),
        ('knowledge', ('truncated',), False),
        ('fold', ('ranges',), []),
        ('siblings', ('rows', 0, 'calls'), 9),
        ('unknown', ('old',), 'answered'),
        ('fresh', ('sibling',), 'blocked'),
        ('integrity', ('rows', 3, 'commits'), 1),
        ('scale', ('rows', 1, 'automatic'), 1),
        ('cuts', ('rows', 7, 'resumedCalls'), 1),
        ('cuts', ('rows', 6, 'exit'), 0),
        ('authorCuts', ('rows', 3, 'versions'), 3),
        ('authorCuts', ('rows', 2, 'coverage'), 101),
        ('clients', ('calls',), 2),
        ('failed', ('attempts',), 4),
        ('late', ('old',), 'accepted'),
        ('targets', ('drafts',), 1),
        ('roundTrip', ('old',), 'accepted'),
    ]
    for case, path, value in cases:
        data = deepcopy(records)
        for row in [*data[0], *data[1]]:
            if row['id'] == case:
                part = row
                for key in path[:-1]:
                    part = part[key]
                part[path[-1]] = value
        try:
            verify.validate(*data)
        except ValueError:
            continue
        raise ValueError(f'accepted {case} {path}')
    print(f'PASS {len(cases)} mutations rejected')


if __name__ == '__main__':
    main()
