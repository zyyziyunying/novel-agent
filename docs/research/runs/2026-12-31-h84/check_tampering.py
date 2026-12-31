"""Corrupt synchronized in-memory copies of the H8.4 evidence, never the files."""
import copy

import verify as v


# Each changed field must fail even if the three replicas all agree.
# For the real wait and cross-process lock there is only one recorded trial.
CASES = [
    ('wait30s', 1, 'automatic'),
    ('wait30s', 0, 'sessions', 0, 'totals', 'activeMs'),
    ('wait30s', 0, 'sessions', 0, 'budget', 'waitMs'),
    ('wait30s', 4, 'sessions', 0, 'events', 7, 'data', 'request'),
    ('wait2h', '取消原要求', 'sessions', 0, 'events', 7, 'data', 'author'),
    ('wait2h', 0, 'sessions', 0, 'events', 8, 'data', 'hydratedUnits'),
    ('near24h', 60_000, 'sessions', 0, 'events', 8, 'data', 'remaining', 'time'),
    ('callBefore', 61_000, 'sessions', 0, 'events', -1, 'at'),
    ('callAt', 0, 'sessions', 0, 'budget', 'unknownCost'),
    ('callAfter', 'waiting', 'sessions', 0, 'phase'),
    ('activeBefore', 0, 'sessions', 0, 'budget', 'activeMs'),
    ('activeAt', 1, 'sessions', 0, 'generation'),
    ('activeAfter', 'waiting', 'sessions', 0, 'phase'),
    ('totalBefore', 86_401_001, 'sessions', 0, 'events', 0, 'data', 'until'),
    ('totalAt', True, 'sessions', 0, 'owner'),
    ('totalAfter', 'ready', 'sessions', 0, 'phase'),
    ('rollback', 1000, 'sessions', 0, 'asOf'),
    ('boot', 'unknown', 'sessions', 0, 'blocked'),
    ('unavailable', 2000, 'sessions', 0, 'asOf'),
    ('sleep', 0, 'sessions', 0, 'totals', 'activeMs'),
    ('concurrent', 2, 'sessions', 0, 'generation'),
    ('staleToken', [], 'outcome', 'blocked'),
    ('replay', False, 'claims', 1, 'replayed'),
    ('replay', 1, 'sessions', 0, 'generation'),
    ('conflict', 'other', 'claims', 0, 'request'),
    ('timeout', 0, 'sessions', 0, 'budget', 'held'),
    ('transport', 10, 'sessions', 0, 'budget', 'requests'),
    ('late', 1, 'sessions', 0, 'events', -1, 'data', 'output'),
    ('late', 1, 'sessions', 0, 'totals', 'paid'),
    ('fold', 16_384, 'sessions', 0, 'events', 0, 'data', 'windowLimit'),
    ('fold', [], 'sessions', 0, 'events', -3, 'data', 'ranges'),
    ('fold', 0, 'sessions', 0, 'events', 16, 'data', 'originalUnits'),
    ('fold', ['lead/e2-1'], 'sessions', 0, 'events', -3, 'data', 'visible'),
    ('fold', 'v1', 'drafts', 0, 'sources', 1, 'version'),
    ('fold', 1, 'claims', 0, 'verifiedUnits'),
    ('unrelated', 'lead/e2-1', 'drafts', 0, 'cited', 0, 'ref'),
    ('hidden', 9, 'outcome', 'changed'),
    ('correctedReport', ['r1'], 'sessions', 1, 'consumed'),
    ('correctedReport', 0, 'sessions', 1, 'totals', 'paid'),
    ('correctedReport', 1000, 'sessions', 1, 'totals', 'activeMs'),
    ('correctedReport', None, 'sessions', 0, 'closedAt'),
    ('edit', 'waiting', 'outcome', 'state'),
    ('revoke', True, 'sessions', 0, 'owner'),
    ('revoke', 0, 'sessions', 0, 'totals', 'waitMs'),
    ('stop', True, 'sessions', 0, 'owner'),
    ('observer', '船夫', 'sessions', 1, 'observer'),
    ('observer', ['read'], 'sessions', 1, 'grants'),
    ('observer', 'leak', 'sessions', 1, 'events', -3, 'data', 'view'),
    ('reject', 'accepted', 'drafts', 0, 'status'),
    ('undo', False, 'actions', -1, 'reused'),
    ('undo', 4, 'drafts', 0, 'selection', 'start'),
    ('undo', 'wrong', 'drafts', 0, 'full'),
    ('downstream', [], 'outcome', 'afterUndo'),
    ('downstream', 'wrong', 'outcome', 'next'),
    ('snapshot', False, 'claims', 0, 'rebuilt'),
    ('gap', False, 'sessions', 0, 'beforeDamage'),
    ('backup', 'done', 'outcome', 'archived'),
    ('foreign', [], 'outcome', 'blocked'),
]

CRASHES = [
    ('controlRun', 0, 'final', 'budget', 'paid'),
    ('controlRun', 'wrong', 'draft', 'reports', 0, 'use', 'reason'),
    ('control', True, 'first', 'owner'),
    ('beforeReserve', 'reserve', 'cut', 'hook'),
    ('reserve', 0, 'first', 'budget', 'reserved'),
    ('reserve', 1, 'events', 3, 'data', 'request'),
    ('reserve', 1, 'restored', 'budget', 'held'),
    ('sent', ['search'], 'trace'),
    ('inFlight', 0, 'final', 'budget', 'unknown'),
    ('inFlight', 0, 'final', 'totals', 'unknownCost'),
    ('event/settle', 1, 'final', 'attempts'),
    ('journal/settle', 4, 'first', 'linked'),
    ('journal/settle', 0, 'receipts', 'verifiedUnits'),
    ('reported', 'received', 'first', 'jobs', 'r2'),
    ('received', ['r2'], 'restored', 'consumed'),
    ('consumed', [], 'restored', 'consumed'),
    ('waiting', 1, 'restored', 'calls'),
    ('waiting', 0, 'events', 1, 'data', 'charge'),
    ('waiting', 'forged', 'events', 1, 'data', 'view'),
    ('waiting', 1, 'events', 4, 'data', 'units'),
    ('waiting', 1, 'events', 4, 'data', 'inner'),
    ('waiting', 'bad', 'events', 3, 'data', 'observation', 'matches', 0, 'digest'),
    ('waiting', False, 'events', 3, 'data', 'private'),
    ('draft', 'wrong', 'body'),
    ('draft', True, 'draft', 'reports', 0, 'use', 'adopt'),
    ('correctBefore', 2, 'first', 'target'),
    ('correctAfter', True, 'draft', 'valid'),
    ('acceptBefore', False, 'receipts', 'registered'),
    ('acceptDuring', 2, 'first', 'revision'),
    ('acceptAfter', False, 'receipts', 'reused'),
    ('released', 1, 'first', 'budget', 'held'),
    ('claimDuring', True, 'receipts', 'claim'),
    ('claimAfter', 1, 'restored', 'generation'),
    ('replied', 'unexpected', 'events', 27, 'data', 'author'),
    ('resumedFlight', 0, 'final', 'budget', 'unknownCost'),
    ('realWait', 9_999_999, 'waitUs'),
    ('lock', False, 'lockDenied'),
]

LIMITS = [
    ('closed', 0, 'activeMs'),
    ('floor', 'allowed', 'blocked'),
    ('receipt', 2, 'calls'),
    ('inFlight', 0, 'unknownCost'),
    ('session', 11, 'requests'),
    ('child', 10, 'calls'),
    ('goal', 33, 'requests'),
    ('fee', 0, 'feeLeft'),
    ('overOutput', 0, 'unknownCost'),
    ('scope', 'ready', 'blocked'),
]


def reject(function, *args):
    try:
        function(*args)
    except AssertionError:
        return
    raise AssertionError(f'altered record passed {function.__name__}')


def mutations(rows, tests, key, check, detail):
    assert {r[key] for r in rows} == {t[0] for t in tests}
    for case, replacement, *path in tests:
        copies = copy.deepcopy([row for row in rows if row[key] == case])
        for row in copies:
            parent = row
            for field in path[:-1]:
                parent = parent[field]
            assert v.encode(parent[path[-1]]) != v.encode(replacement), (case, path)
            parent[path[-1]] = replacement
        for row in copies:
            # Check each bad copy in isolation, without the repeatability test.
            reject(check, row)
        if detail:
            print('rejected', case, '.'.join(map(str, path)))


def main():
    args = v.options()
    cases, crashes, limits = (v.H83.read(path) for path in (args.cases, args.crash, args.limits))
    original = v.digest([cases, crashes, limits])
    v.verify(cases, crashes, limits)
    mutations(cases, CASES, 'case', v.check_case, args.detail)
    mutations(crashes, CRASHES, 'point', v.crash, args.detail)
    mutations(limits, LIMITS, 'case', v.check_probe, args.detail)
    for i, records in enumerate((cases, crashes, limits)):
        for changed in (records[1:], records + records[-1:], records[::-1]):
            matrix = [cases, crashes, limits]
            matrix[i] = changed
            reject(v.matrix, *matrix)
    assert original == v.digest([cases, crashes, limits])
    print('PASS', len(CASES), 'case mutations,', len(CRASHES), 'crash mutations,',
          len(LIMITS), 'probe mutations and 9 matrix changes')


if __name__ == '__main__':
    main()
