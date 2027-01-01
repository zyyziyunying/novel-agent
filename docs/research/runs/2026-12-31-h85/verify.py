"""Offline H8.5 exit checks. Read JSONL only, never open a work or invoke Dart."""
import argparse
import json
import runpy
from pathlib import Path
from types import SimpleNamespace

import matrix
import paired
import repeated

if not __debug__:
    raise RuntimeError('Assertions must be enabled')

HERE = Path(__file__).resolve().parent
H83, H84 = paired.H, paired.R
read, encode, same = H83.read, H83.encode, H84.same
PLAN = paired.PLAN
assert H83.sha(HERE / 'cases.json') == '96b7e754c85891b190c92814f1570bb61ac80ed218bf4eabb2dd5336c65b1813'
for name, pin in PLAN['frozenManifest'].items():
    assert H83.sha(H83.archive(name) / 'SHA256SUMS') == pin
H82 = SimpleNamespace(**runpy.run_path(str(H83.archive('h82') / 'verify.py')))
H81 = SimpleNamespace(**H82.BASE)
assert PLAN['additional']['extraPoints'] == H84.PLAN['points'][16:]
assert PLAN['matrix']['recallLimits'] == H82.RULES['limits']['reread']
FILES = ('baseline', 'projection', 'special', 'author', 'consistency',
         'functional', 'limits', 'recovery', 'h7', 'h8', 'story', 'repeat7', 'repeat8', 'exit')


def compatibility(old, new):
    """The original second search is an explicit negative control."""
    [a], [b] = old, new
    team = H83.PRIOR['team']
    ferry = H81.FERRY
    search = dict(kind='tool', name='search', args={'query': '陈默'})
    actions = [search, search]
    for n in (1, 2):
        actions.append(dict(kind='delegate', name='spawn', args=dict(
            key=f'issue-{n}', mode='fresh', question='哪一处动静最易泄露身份？',
            purpose='决定是否保留节奏', deliverable='observation', until=101,
            stop='找到直接依据或说明缺口', refs=[], preset=None)))
    for text in reversed(ferry['report']):
        actions.append(dict(kind='report', refs=[], counterRefs=[], gaps=[], text=text))
    for run in team['consumed']:
        actions.append(dict(kind='delegate', name='wait', args=dict(key='wait-' + run, run=run)))
    actions.extend([dict(kind='ask', text='要保留姓名还是删去？'),
                    dict(kind='replace', text=ferry['replacement'], refs=['lead/e2-1'],
                         uses=[dict(run='r2', adopt=False, reason='作者要求保留姓名'),
                               dict(run='r1', adopt=True, reason='符合只听说的证词')])])
    lo, hi = ferry['selection']
    body = ferry['original'][:lo] + ferry['replacement'] + ferry['original'][hi:]
    assert H83.digest(body) == team['body']
    trace = 'search search2 spawn1 spawn2 r2 r1 wait2 wait1 ask draft'.split()
    refs = [f'lead/e{i}-{j}' for i in (1, 2) for j in range(1, 6)]
    old_budget = repeated.check(a, ferry, actions, trace, False)
    budget = repeated.check(b, ferry, actions, trace, True)
    same(a, dict(phase='done', ranges=team['ranges'], wire=a['wire'], events=a['events'],
                 arm='h7', case='repeat', result='done', reason=None, responses=actions,
                 trace=trace, attempts=team['calls'], refs=refs, budget=old_budget,
                 consumed=team['consumed'], jobs=dict.fromkeys(team['consumed'], 'consumed'),
                 cited=[team['citation']], body=body, revision=2, undo=True, decisions=actions),
         'original ten steps')
    same(b, dict(phase='failed', ranges=[], wire=b['wire'], events=b['events'],
                 arm='h8', case='repeat', result='stopped', reason='noProgress',
                 responses=actions[:2], trace=trace[:2], attempts=2, refs=refs[:5],
                 budget=budget, consumed=[], jobs={}, cited=[], body=ferry['original'],
                 revision=0, undo=False, decisions=[search]), 'second search refused')


def shutdown(rows, functional):
    [row] = rows
    loss = next(r for r in functional if r['case'] == 'transport')
    s = loss['sessions'][0]
    assert s['budget']['unknown'] == 1
    sent = next(e['data'] for e in s['events'] if e['kind'] == 'reserve')
    charge = sent['inner'] + H84.LIMIT['singleOutput'] * H84.LIMIT['outRate']
    assert charge == s['budget']['unknownCost'] == 11380
    audit = dict(format=203, events=['start', 'reserve', 'sent'], sent=True,
                 input=sent['inner'], charge=charge, balance=s['budget'])
    legacy = dict(rejectedTicket=True, format=7, phase='done', calls=2,
                  draft=H83.PLAN['B'], revision=0)
    denied = dict(start='draft_conflict', recover='draft_conflict', unknown='unknown',
                  step='draft_conflict', reply='draft_conflict')
    expected = dict(format=8, lost=loss['outcome'], blocked=denied, enabled=False,
                    epoch=1, calls=2, automatic=0, before=s['budget'], after=s['budget'],
                    drafts=0, revision=0, audit=audit, legacy=legacy, unchanged=True)
    same(row, expected, 'disabled site, retained unknown and separate legacy work')


def earlier(data, folder, quick, detail):
    if not quick:
        H81.matrix(folder / 'baseline.jsonl', False)
        H82.matrix(folder / 'projection.jsonl', False)
    H81.author(folder / 'author.jsonl')
    assert (folder / 'author.jsonl').read_bytes() == (H81.HERE / 'author.jsonl').read_bytes()
    H82.special(folder / 'special.jsonl')
    named = data['special'][2]
    assert [named['at'], *[named['reread'][k] for k in ('attempts', 'units')]] == PLAN['matrix']['namedRecall']
    stats = matrix.check(PLAN['matrix'], H81, data['baseline'], data['projection'],
                         read(H81.HERE / 'matrix.jsonl'), read(H82.HERE / 'matrix.jsonl'),
                         encode, detail)
    H83.verify(data['consistency'], detail)
    for row, old in zip(data['consistency'], read(H83.HERE / 'results.jsonl'), strict=True):
        same(H83.stable(row), H83.stable(old), 'H8.3 stable transaction')
    H84.verify(data['functional'], data['recovery'], data['limits'], detail)
    for name, filename in [('functional', 'results'), ('limits', 'limits'), ('recovery', 'crash')]:
        current = data[name]
        assert len(current) == PLAN['additional'][name]
        for row, old in zip(current, read(H84.HERE / (filename + '.jsonl')), strict=True):
            if row.get('point') != 'realWait':
                same({k: v for k, v in row.items() if k != 'reopenUs'},
                     {k: v for k, v in old.items() if k != 'reopenUs'}, name)
    stats['recoveryUs'] = matrix.timing([r['reopenUs'] for r in data['recovery']
                                         if r['point'] in H84.PLAN['points']])
    return stats


def verify(folder, quick=False, detail=False):
    data = {name: read(folder / (name + '.jsonl')) for name in FILES}
    stats = earlier(data, folder, quick, detail)
    compatibility(data['repeat7'], data['repeat8'])
    shutdown(data['exit'], data['functional'])
    pairs = paired.verify(data['h7'], data['h8'], data['story'])
    print('trajectory metrics', json.dumps(stats, ensure_ascii=False))
    print('paired metrics', json.dumps(pairs, ensure_ascii=False))
    print('PASS G01-G12', sum(map(len, data.values())), 'JSONL records,',
          'pinned prefix comparison' if quick else 'independent wire reconstruction',
          '+ repeat incompatibility + shutdown')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--data', type=Path, default=HERE)
    parser.add_argument('--detail', action='store_true')
    parser.add_argument('--quick', action='store_true',
                        help='use frozen frame proofs instead of re-encoding every matrix wire')
    args = parser.parse_args()
    verify(args.data, args.quick, args.detail)
