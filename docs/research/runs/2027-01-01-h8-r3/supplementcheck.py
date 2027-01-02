"""Independent review only. Check the first candidate and final candidate separately."""
from collections import Counter
import json

REPORT = ('settle', 'journal/cancelChild', 'journal/received')
CUTS = dict(stop=REPORT, expireRelease=('journal/reserve', 'journal/release'),
            wrongDraft=('journal/settle',), wrongReport=('settle',), wrongRelease=('reserve',),
            wrongGeneration=('reserve',), editedDraft=('journal/settle',), editedAsk=('journal/settle',),
            recover=REPORT, replayCancel=REPORT,
            expireReport=REPORT, replayPrefix=REPORT, correctRelease=('reserve', 'journal/release'))
CANCEL = dict(op='cancelChild', request='cancel', run='r2', token=False)


def interrupted_recovery(case, fixed):
    """Recovery must validate ownership before appending an event in another database."""
    report = case == 'wrongReport'
    generation = case == 'wrongGeneration'
    events = [['start', 'lead']]
    if report:
        for run in ('lead', 'r1'):
            events.extend([[key, run] for key in ('reserve', 'sent', 'settle')])
    else:
        events.append(['reserve', 'lead'])
    # The same first schedule and reader as B35. The unsent request in B43
    # holds its full 3,188-unit input plus 2,048 units of maximum output.
    paid, reserved = (9074, 0) if report else (0, 3188 + 2048 * 4)
    totals = dict(activeMs=0, waitMs=0, paid=paid, reserved=reserved, unknownCost=0,
                  requests=2 if report else 1, feeLeft=245760-paid-reserved)
    before = dict(cursor=len(events), linked=len(events), generation=2 if generation else 1, owner=False,
                  consumed=[], jobs={'r1': 'reported'} if report else {}, totals=totals,
                  events=events, books=0, cancelled=None, pendingCancel=0, step='empty', goal='active')
    middle = before.copy()
    recovery = {'error': 'checkpoint_conflict' if generation else 'request_conflict'}
    if not fixed:
        if report:
            middle.update(cursor=8, linked=8, generation=2, owner=True,
                          jobs={'r1': 'received'}, events=events + [['received', 'r1']])
            recovery = dict(op='recover', request='recover', phase='ready', cursor=8, token=True)
        else:
            middle.update(cursor=3, events=events + [['release', 'lead']],
                          totals=dict(totals, reserved=0, requests=0, feeLeft=245760))
            recovery = {'error': 'checkpoint_conflict'}
            if generation:
                middle.update(linked=3, generation=3, owner=True, step='published')
                recovery = dict(op='recover', request='recover', phase='ready', cursor=3, token=True)
    after = dict(middle, owner=False, goal='revoke')
    replay = {'step': {'error': 'request_conflict'}}
    if generation:
        replay['step'] = ({'error': 'checkpoint_busy'} if fixed else
                          dict(request='step', phase='ready', released=True, cursor=3, token=True))
    return dict(id=case, cuts=[dict(hook=CUTS[case][0], exit=-9)], before=before,
                recover=recovery, middle=middle, end=dict(op='revoke', request='end', token=False),
                after=after, first=replay, again=replay, reopened=after, calls=int(report),
                automatic=0, revision=0, proposals=0, unchanged=True)


def edited(case, fixed):
    # The author saved c2 after the second result committed, but before linking.
    events = [['start', 'lead']] + [[key, 'lead'] for key in ('reserve', 'sent', 'settle')] * 2
    draft = case == 'editedDraft'
    paid = 3188 + 4 * 53 + 3784 + 4 * (58 if draft else 30)
    totals = dict(activeMs=0, waitMs=0, paid=paid, reserved=0, unknownCost=0,
                  requests=2, feeLeft=245760-paid)
    before = dict(cursor=7, linked=6, generation=1, owner=False, consumed=[], jobs={}, totals=totals,
                  events=events, books=0, cancelled=None, pendingCancel=0, step='empty', goal='active')
    after = dict(before, linked=7, step='published') if fixed else before
    replay = {'step': {'error': 'checkpoint_busy'}}
    if fixed:
        replay['step'] = dict(request='step', kind='settle', cursor=7, released=False,
                              historical=True, token=False, phase='done' if draft else 'waiting')
    denied = {'error': 'draft_conflict'}
    return dict(id=case, cuts=[dict(hook='journal/settle', exit=-9)], before=before,
                recover=denied, middle=after, after=after, first=replay, again=replay,
                reopened=after, calls=2, automatic=0, revision=1, proposals=0, sealed=True,
                denied=dict(recover=denied, step=denied), unchanged=True)


def expected(case, fixed):
    if case.startswith('edited'):
        return edited(case, fixed)
    if case in ('wrongReport', 'wrongRelease', 'wrongGeneration'):
        return interrupted_recovery(case, fixed)
    report = CUTS[case] == REPORT
    draft = case == 'wrongDraft'
    active = case == 'recover'
    expire = case.startswith('expire')
    early = case == 'replayCancel' or case == 'replayPrefix' and fixed
    events = [['start', 'lead']]
    for run in (['lead', 'lead', 'r1'] if report else ['lead', 'lead'] if draft else []):
        events.extend([[key, run] for key in ('reserve', 'sent', 'settle')])
    if report:
        events.extend([['cancelChild', 'r2'], ['received', 'r1']])
    elif not draft:
        events.extend([['reserve', 'lead'], ['release', 'lead']])
    paid = 15788 if report else 7416 if draft else 0
    totals = dict(activeMs=86400000 if expire else 0, waitMs=0, paid=paid,
                  reserved=0, unknownCost=0, requests=3 if report else 2 if draft else 0,
                  feeLeft=245760-paid)
    before = dict(cursor=len(events), linked=11 if early else 10 if report else 6 if draft
                  else 1 if expire else 2, generation=1, owner=False, consumed=[],
                  jobs={'r1': 'received', 'r2': 'cancelled'} if report else {},
                  totals=totals, events=events, books=0, cancelled='r2' if early else None,
                  pendingCancel=int(report and not early),
                  step='pending' if case == 'expireRelease' else 'empty', goal='active')
    result = dict(id=case, cuts=[dict(hook=h, exit=-9) for h in CUTS[case]], before=before,
                  calls=1 if report else 2 if draft else 0, automatic=0, revision=0,
                  proposals=0, unchanged=True)
    if early:
        result['preReplay'] = CANCEL
    elif case == 'replayPrefix':
        result['preReplay'] = {'error': 'draft_conflict'}
    mid = before.copy()
    if active or draft and not fixed:
        mid.update(generation=2, owner=True, books=int(draft), linked=len(events))
        result['recover'] = dict(op='recover', request='recover',
                                 phase='done' if draft else 'ready', cursor=len(events), token=True)
    elif draft:
        # The journal itself is intact. The occupied ID has a different fingerprint.
        result['recover'] = {'error': 'request_conflict'}
    elif expire:
        result['recover'] = {'error': 'expired'}
    if report and (active or expire and fixed):
        mid.update(pendingCancel=0, cancelled='r2')
    if active or expire and (report or fixed):
        mid.update(step='published', linked=len(events))
    after = mid.copy()
    if not active and not expire:
        op = 'revoke' if draft else 'correct' if case == 'correctRelease' else 'stop'
        result['end'] = dict(op=op, request='end', token=False)
        after.update(owner=False, goal='active' if op == 'correct' else op)
        if report and (early or fixed):
            after.update(pendingCancel=0, cancelled='r2')
        if not draft and (early or fixed or not report):
            after.update(step='published', linked=len(events))
    if draft:
        record = {'error': 'request_conflict'}
    elif after['step'] != 'published':
        record = {'error': 'checkpoint_busy'}
    else:
        token = active or case == 'correctRelease' and not fixed
        record = dict(request='step', phase='ready', released=not report, cursor=len(events), token=token)
        if not token:
            record.update(historical=True, kind='received' if report else 'release')
    replay = {'step': record}
    if report:
        replay['cancel'] = CANCEL if after['cancelled'] else {'error': 'expired' if expire else 'draft_conflict'}
    result.update(middle=mid, after=after, first=replay, again=replay, reopened=dict(after, owner=False))
    return result


def verify(rows, fixed):
    assert Counter(r['id'] for r in rows) == Counter(CUTS.keys())
    for row in rows:
        wanted = expected(row['id'], fixed)
        assert row.keys() == wanted.keys(), row['id']
        for field in wanted:
            assert json.dumps(row[field], sort_keys=True) == json.dumps(wanted[field], sort_keys=True), (
                row['id'], field, row[field], wanted[field])
    return dict(checks=len(rows), kills=sum(len(r['cuts']) for r in rows))
