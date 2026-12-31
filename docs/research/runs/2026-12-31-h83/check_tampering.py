"""Run the H8.3 verifier on modified in-memory copies. Never edit a run."""
import copy

import verify as v


def change(value, *path):
    def mutate(row):
        target = row
        for field in path[:-1]:
            target = target[field]
        target[path[-1]] = value
    return mutate


def change_frame(value, field):
    return change(value, 'sessions', 0, 'frames', -1, field)


def authored_lie(row):
    # Also change the decision and recompute the candidate digest. Even
    # mutually consistent rows must have a factual basis in the frozen task.
    draft = row['drafts'][0]
    forged = '林舟亲眼认出了陈默的笔迹'
    row['sessions'][0]['frames'][-1]['decision']['text'] = forged
    draft.update(fragment=forged, full=v.digest(v.body(forged)))


def rejected(name, sample):
    try:
        v.verify(sample)
    except AssertionError:
        return
    raise AssertionError(f'accepted altered H8.3 record: {name}')


def main():
    args = v.options()
    v.check_archives()
    original = v.read(args.results)
    v.verify(original)
    fingerprint = v.digest(original)
    tests = [
        ('first', 'changed selection', change(4, 'drafts', 0, 'selection', 'start')),
        ('first', 'unsupported claim', authored_lie),
        ('first', 'outside selection', change(v.digest('越界'), 'drafts', 0, 'full')),
        ('first', 'wrong source version', change('v3', 'drafts', 0, 'sources', 0, 'version')),
        ('first', 'changed digest', change('wrong', 'drafts', 0, 'sources', 0, 'digest')),
        ('first', 'stolen citation', change('r1/e1-1', 'drafts', 0, 'cited', 0, 'ref')),
        ('first', 'unknown scope', change(99, 'sessions', 0, 'scope', 'last')),
        ('first', 'extra read', change(1, 'sessions', 0, 'extra')),
        ('first', 'expired', change_frame(0, 'msLeft')),
        ('first', 'wrong budget', change_frame(1, 'outer')),
        ('first', 'wrong size', change_frame(2, 'units')),
        ('first', 'changed actor view', change_frame('wrong', 'view')),
        ('first', 'missing callback', lambda row: row['sessions'][0]['frames'].pop()),
        ('add', 'borrowed draft', change('g', 'drafts', 1, 'session')),
        ('add', 'missing parent', change(None, 'sessions', 1, 'parent')),
        ('add', 'removed correction', change('旧指令', 'sessions', 1, 'instruction')),
        ('cancel', 'revived branch', change(True, 'drafts', 1, 'valid')),
        ('retry', 'increased rights', change(['delegate', 'edit', 'read'], 'sessions', -1, 'grants')),
        ('correctDraft', 'revived draft', change(True, 'drafts', 0, 'valid')),
        ('correctPending', 'old target', change(1, 'sessions', -1, 'target')),
        ('reselect', 'retired round', change(True, 'drafts', 1, 'valid')),
        ('foldDeliver', 'overlapping ranges', change_frame([[2, 2], [2, 3]], 'ranges')),
        ('foldDeliver', 'hidden first read', change_frame(0, 'originalUnits')),
        ('foldRegister', 'unreported rehydration', change_frame(0, 'hydratedUnits')),
        ('foldRegister', 'missing dependency', lambda row: row['drafts'][0]['sources'].pop(1)),
        ('foldAccept', 'invisible citation', change_frame(['lead/e2-1'], 'refs')),
        ('foldRestore', 'restored old eligibility', change(True, 'drafts', 0, 'valid')),
        ('before', 'wrong chronology', change(30, 'outcome', 'witness')),
        ('after', 'premature knowledge', change([3], 'outcome', 'knowledge')),
        ('none', 'missing review', change([3], 'outcome', 'reviews')),
        ('edit', 'reused summary', change(False, 'outcome', 'summaryStale')),
        ('edit', 'missing dependency check', lambda row: row['actions'].pop(1)),
        ('memory', 'another observer', change('船夫', 'sessions', 0, 'observer')),
        ('privateNoise', 'private fact leaked', change(1, 'outcome', 'privateHits')),
        ('revoke', 'auto-dispatch', change(1, 'outcome', 'automatic')),
        ('stop', 'lost resume receipt', change(False, 'outcome', 'restoreReplayed')),
        ('wrongReplay', 'replaced request', change('other', 'actions', -1, 'request')),
        ('early', 'unreviewed testimony', change([], 'outcome', 'reviewed')),
        ('early', 'old source', change('v2', 'drafts', -1, 'sources', 0, 'version')),
        ('lateGap', 'knowledge backdated', change('done', 'outcome', 'phase')),
        ('lateGap', 'old scope', change(2, 'sessions', -1, 'scope', 'last')),
        ('lateLimited', 'revived proposal', change(True, 'drafts', 1, 'valid')),
        ('lateLimited', 'borrowed memory', change('memory', 'sessions', -1, 'parent')),
        ('opposite', 'lost dissent', lambda row: row['drafts'][0]['reports'].pop(0)),
        ('opposite', 'reversed choice', change(True, 'drafts', 0, 'reports', 0, 'use', 'adopt')),
        ('lateReply', 'unknown attempt', change(1, 'outcome', 'unknown')),
        ('oneRound', 'duplicate registration', change(2, 'outcome', 'registrations')),
        ('acceptFirst', 'unauthorized undo', change(v.digest(v.ORIGINAL), 'outcome', 'final')),
        ('correctionFirst', 'accepted after correction', change('accepted', 'drafts', 0, 'status')),
        ('revokeFirst', 'reused refusal', change('accepted', 'outcome', 'status')),
        ('reject', 'lost rejection receipt', lambda row: row['actions'].pop()),
        ('reject', 'lost coverage', change([101, 100], 'outcome', 'coverage')),
        ('restore', 'restored different chapter', change('wrong', 'outcome', 'final')),
        ('restore', 'lost receipt', change(False, 'outcome', 'restoreReplayed')),
        ('restore', 'double acceptance', change(False, 'actions', -2, 'reused')),
        ('downstream', 'cleared review on undo', change([], 'outcome', 'afterUndo')),
        ('downstream', 'missing rebuild', change([], 'outcome', 'reextracted')),
        ('downstream', 'changed successor', change('wrong', 'outcome', 'next')),
    ]
    # Apply each mutation to all repetitions. Agreement between three bad
    # copies must never be enough to satisfy the independent assertions.
    for case, name, mutate in tests:
        sample = copy.deepcopy(original)
        copies = [r for r in sample if r['case'] == case]
        assert len(copies) == v.PLAN['samples']
        for row in copies:
            before = v.digest(row)
            mutate(row)
            assert v.digest(row) != before, name
        rejected(name, sample)
        if args.detail:
            print('rejected', case, name)
    rejected('missing branch', original[:-1])
    rejected('duplicated branch', original + [original[-1]])
    rejected('wrong order', original[::-1])
    assert fingerprint == v.digest(original)
    print('PASS', len(tests), 'mutations in all three copies and 3 matrix changes')


if __name__ == '__main__':
    main()
