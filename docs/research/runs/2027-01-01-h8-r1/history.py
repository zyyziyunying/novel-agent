"""Verify one supplementary correction at the durable reply boundary."""
import json

ANSWER = '别写成亲见，明确说是听说。'
CORRECTION = '只核对当时的信封。'


def _snapshot(fixed, retired):
    # Frozen R02 search and ask. Neither the reply nor its receipt is a call.
    paid = 3188 + 4 * 53 + 3784 + 4 * 30
    linked = fixed and retired
    return dict(phase='ready', cursor=8, linked=8 if linked else 7, generation=1,
                owner=False, attempts=2, logged=[ANSWER], dialog=[ANSWER] if linked else [],
                state='cancelled' if retired else 'waiting', stepIds=int(fixed), paid=paid, unknown=0)


def verify(rows, fixed: bool) -> dict:
    receipt = (dict(request='answer', historical=True, cursor=8, released=False, phase='ready')
               if fixed else dict(blocked='draft_conflict'))
    retired = _snapshot(fixed, True)
    expected = [dict(
        id='history', sample=0, cut=dict(hook='journal/reply', exit=-9),
        before=_snapshot(fixed, False), retired=retired, final=retired,
        correct='correct', sameControl=True, receipt=receipt, replay=receipt,
        mismatch=dict(blocked='request_conflict' if fixed else 'draft_conflict'),
        restore='draft_conflict',
        fresh=dict(target=2, goal=CORRECTION, instruction=CORRECTION, grants=[],
                   history=0, tools=0, canEdit=False, inherited=False, phase='waiting'),
        automatic=0, calls=['g', 'g', 'new'], revision=0, proposals=0,
        sameHeads=True, sameCoverage=True,
    )]
    # Exact shape also rejects any token, hidden activation or duplicate receipt.
    def encode(data):
        return json.dumps(data, sort_keys=True, ensure_ascii=False, allow_nan=False)

    if encode(rows) != encode(expected):
        raise AssertionError('Unexpected correction or retired reply replay')
    return dict(records=1, kills=1, historical=int(fixed), automatic=0)
