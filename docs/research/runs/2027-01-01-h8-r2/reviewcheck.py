"""Cross-command checks found in the independent review. Not matrix scores."""
import json
from pathlib import Path

HERE = Path(__file__).resolve().parent / 'review'


def same(rows, expected):
    def canonical(value):
        return json.dumps(value, sort_keys=True, allow_nan=False)
    assert canonical(rows) == canonical(expected), 'order check mismatch'


def rounds(rows, fixed):
    want = []
    for hook in ['event/reply', 'journal/reply', 'reply']:
        unmatched = hook == 'journal/reply'
        busy = fixed and unmatched
        committed = hook != 'event/reply'
        delivered = hook == 'reply' or busy
        want.append(dict(
            hook=hook, exit=-9, first='checkpoint_busy' if busy else 'reselect',
            recorded=not busy, control=1 if busy else 2,
            restore='recover' if busy else 'draft_conflict',
            answer='ready' if delivered else 'notExecuted' if fixed else 'checkpoint_busy',
            retry='reselect', add='checkpoint_busy' if unmatched and not fixed else 'add',
            cursor=7+int(committed), linked=7+int(delivered), round=2, revision=0,
            automatic=0, dialog=['别写成亲见，明确说是听说。'] if delivered else []))
    same(rows, want)


NEGATIVE = dict(work='ferry', request='branch', root='g', op='cancelChild',
                session='g', run='r1', notExecuted=True)


def cross(rows, fixed):
    want = []
    for op in ('other', 'report', 'stop', 'revoke', 'correct', 'cancel', 'retry', 'alternateReplay'):
        direct = op == 'alternateReplay'
        cancelled = op == 'other' or direct
        done = fixed or not direct
        cuts = (['intent/after', 'journal/cancelChild'] if direct else
                ['event/reserve', 'intent/after'])
        want.append(dict(
            op=op, cuts=cuts, receipt=NEGATIVE if done else None,
            replay=NEGATIVE if done else dict(blocked='draft_conflict'),
            events=[dict(request='alternate')] if cancelled else [],
            child='cancelled' if cancelled else 'received' if op == 'report' else 'ready',
            revision=0, automatic=0, calls=int(op == 'report'), intent=int(not done)))
    same(rows, want)


def verify(folder, read):
    for fixed in (False, True):
        rounds(read(folder / ('after-round.jsonl' if fixed else 'before-round.jsonl')), fixed)
        cross(read(folder / 'cross.jsonl' if fixed else HERE / 'cross-first.jsonl'), fixed)
        # These development observations are not runs of R1, which had no
        # cancellation claim. Check their attribution and terminal result.
        original = read(HERE / ('intent-resolved.jsonl' if fixed else 'intent-observed.jsonl'))
        assert len(original) == 2
        for row, action in zip(original, ('cancelChild', 'ready'), strict=True):
            assert row['superseding'] == action
            assert row['retry'] == row['repeat'] == ('notExecuted' if fixed else 'draft_conflict')
            assert row['reader'] == 'notExecuted' and row['correct'] == 'correct'
            assert not row['automatic'] and not row['revision']
            for snap in ('linked', 'final'):
                same(row[snap]['receipt'], NEGATIVE if fixed else None)
                same(row[snap]['branchStep'], None if fixed else 'pending')
    print('PASS independent order checks: 8 cancellation paths and 3 registration paths')
