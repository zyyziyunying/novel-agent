"""Negative checks against synchronized copies of the paired H8.5 records."""
import argparse
import copy
from pathlib import Path

import paired as v


# Apply every shared corruption to both sides and to all three samples.
# Independently checking each bad copy prevents cross-arm agreement or
# agreement between replicas from masking the corruption.
SHARED = [
    ('direct', 'bad', 'source', 'pins', 0, 'digest'),
    ('direct', 'v1', 'draft', 'sources', 0, 'version'),
    ('direct', '亲眼所见', 'draft', 'fragment'),
    ('direct', 0, 'events', 1, 'data', 'units'),
    ('direct', 0, 'trace', 0, 'time'),
    ('direct', 1, 'trace', 0, 'normalized'),
    ('direct', 0, 'used', 'units'),
    ('direct', 0, 'used', 'normalized'),
    ('direct', 0, 'used', 'callbacks'),
    ('namesake', 'draft', 'result'),
    ('namesake', '亲眼所见', 'events', -1, 'data', 'decision', 'text'),
    ('memory', '船夫', 'source', 'observer'),
    ('memory', ['edit', 'memory'], 'source', 'grants'),
    ('privateNoise', 'wrong', 'source', 'pins', 0, 'origin'),
    ('privateNoise', 'wrong', 'trace', -1, 'view'),
    ('accept', True, 'draft', 'reports', 0, 'use', 'adopt'),
    ('accept', 'r1', 'draft', 'reports', 0, 'run'),
    ('accept', 'leak', 'events', 12, 'data', 'decision', 'text'),
    ('accept', 0, 'used', 'schedules'),
    ('accept', 0, 'used', 'actors'),
    ('accept', 0, 'used', 'output'),
    ('accept', 'changed', 'body'),
    ('reject', 'accepted', 'draft', 'status'),
    ('reject', False, 'receipts', 'reused'),
    ('revoke', True, 'restored', 'owner'),
    ('correct', True, 'draft', 'valid'),
    ('control', True, 'first', 'owner'),
    ('beforeReserve', 'reserve', 'cut', 'hook'),
    ('reserve', 0, 'first', 'budget', 'held'),
    ('reserve', 1, 'restored', 'budget', 'held'),
    ('inFlight', 0, 'final', 'budget', 'unknown'),
    ('event/settle', 1, 'final', 'attempts'),
    ('journal/settle', 4, 'first', 'linked'),
    ('reported', 'received', 'first', 'jobs', 'r2'),
    ('received', 'consumed', 'restored', 'jobs', 'r2'),
    ('consumed', [], 'restored', 'consumed'),
    ('waiting', 0, 'restored', 'calls'),
    ('waiting', '冒用回答', 'events', 27, 'data', 'author'),
    ('waiting', 0, 'reopenUs'),
    ('draft', 'r1/e1-1', 'draft', 'cited', 0, 'ref'),
    ('correctBefore', 2, 'first', 'target'),
    ('correctAfter', 'done', 'result'),
    ('acceptBefore', 0, 'first', 'revision'),
    ('acceptDuring', 2, 'first', 'revision'),
    ('acceptAfter', 3, 'final', 'revision'),
]

MODERN = [
    ('direct', 0, 'events', 1, 'data', 'inner'),
    ('direct', 0, 'events', 1, 'data', 'remaining', 'time'),
    ('memory', 0, 'final', 'totals', 'paid'),
    ('accept', 2, 'events', 1, 'data', 'request'),
    ('accept', 1, 'events', 4, 'data', 'inner'),
    ('reserve', 0, 'first', 'budget', 'reserved'),
    ('inFlight', 0, 'final', 'budget', 'unknownCost'),
    ('waiting', 0, 'receipts', 'verifiedUnits'),
    ('waiting', 0, 'receipts', 'verifiedFrames'),
    ('revoke', None, 'clock', 'closedAt'),
    ('correct', None, 'clock', 'newAt'),
]

STORIES = [
    ('earlyReject', 1, 'automatic'),
    ('earlyReject', 0, 'claims', 0, 'verifiedUnits'),
    ('earlyReject', 'ready', 'claims', 0, 'phase'),
    ('earlyReject', [], 'sessions', 1, 'frames', 5, 'ranges'),
    ('earlyReject', 0, 'sessions', 1, 'events', -3, 'data', 'hydratedUnits'),
    ('earlyReject', 1, 'sessions', 1, 'totals', 'requests'),
    ('earlyReject', '更正前', 'sessions', 1, 'events', 19, 'data', 'author'),
    ('earlyReject', 7, 'drafts', 1, 'sources', 1, 'chapter'),
    ('earlyReject', True, 'drafts', 0, 'valid'),
    ('earlyReject', 'accepted', 'drafts', 1, 'status'),
    ('earlyReject', [], 'outcome', 'reviewed'),
    ('earlyUndo', 'wrong', 'outcome', 'accepted'),
    ('earlyUndo', 'v2', 'drafts', 2, 'cited', 0, 'version'),
    ('earlyUndo', 4, 'drafts', 2, 'selection', 'start'),
    ('earlyUndo', 'incorrect', 'drafts', 2, 'full'),
    ('earlyUndo', False, 'actions', -1, 'reused'),
    ('earlyUndo', [], 'outcome', 'afterUndo'),
    ('lateAsk', 'done', 'outcome', 'phase'),
    ('lateAsk', 0, 'outcome', 'witness'),
    ('lateAsk', '可确认', 'sessions', -1, 'events', -1, 'data', 'decision', 'text'),
    ('lateAsk', 2, 'sessions', -1, 'scope', 'last'),
    ('lateAsk', '船夫', 'sessions', 2, 'observer'),
    ('lateAsk', 'lead/e1-1', 'sessions', 2, 'events', 3, 'data', 'observation', 'matches', 0, 'digest'),
    ('lateReject', 1, 'outcome', 'memory', 'privateHits'),
    ('lateReject', 0, 'outcome', 'waits', 2, 'ms'),
    ('lateReject', 'accepted', 'drafts', 2, 'status'),
    ('lateReject', 'lead/e2-1', 'drafts', 2, 'cited', 0, 'ref'),
    ('lateUndo', 'wrong', 'outcome', 'next'),
    ('lateUndo', 'wrong', 'outcome', 'final'),
    ('lateUndo', [], 'outcome', 'reviews'),
    ('lateUndo', [], 'outcome', 'reextracted'),
    ('lateUndo', True, 'drafts', 2, 'valid'),
    ('lateUndo', 1, 'actions', 104, 'revision'),
]


def reject(function, *args):
    try:
        function(*args)
    except AssertionError:
        return
    raise AssertionError('accepted altered evidence: ' + function.__name__)


def change_all(rows, mutations, inspect):
    for name, value, *path in mutations:
        copies = copy.deepcopy([row for row in rows if row['case'] == name])
        assert len(copies) == 3
        for row in copies:
            parent = row
            for field in path[:-1]:
                parent = parent[field]
            assert v.encode(parent[path[-1]]) != v.encode(value), (name, path)
            parent[path[-1]] = value
        for row in copies:
            reject(inspect, row)


def run(h7, h8, story):
    streams = [h7, h8, story]
    original = v.digest(streams)
    v.verify(*streams)
    assert {r['case'] for r in h7} == {change[0] for change in SHARED}
    assert {r['case'] for r in story} == {change[0] for change in STORIES}
    for rows in (h7, h8):
        change_all(rows, SHARED, v.check_pair)
    change_all(h8, MODERN, v.check_pair)
    change_all(story, STORIES, v.check_story)
    for i, rows in enumerate(streams):
        for altered in (rows[:-1], rows + rows[:1], rows[::-1]):
            args = streams.copy()
            args[i] = altered
            reject(v.matrix, *args)
    # The comparison uses exact totals. A rounded percentage cannot grant
    # even one additional UTF-16 unit at the boundary.
    assert v.input_delta(100_000, 105_000) == 5
    reject(v.input_delta, 100_000, 105_001)
    assert v.digest(streams) == original
    return dict(h7=len(SHARED), h8=len(SHARED) + len(MODERN),
                story=len(STORIES), matrix=9, threshold=1)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for arm in ('h7', 'h8', 'story'):
        parser.add_argument('--' + arm, type=Path, default=v.HERE / (arm + '.jsonl'))
    args = parser.parse_args()
    result = run(v.H.read(args.h7), v.H.read(args.h8), v.H.read(args.story))
    print('PASS', result, sum(result.values()), 'rejections')
