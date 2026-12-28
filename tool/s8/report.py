"""Offline checks for the frozen S8 run. No provider access or database writes."""
import json
from pathlib import Path
import re

root = Path(__file__).resolve().parents[2]
run = root / 'docs/research/runs/2026-12-28-s8'
policy = json.loads((root / 'tool/s1/protocol.json').read_text())
expected = json.loads((root / 'tool/s8/case.json').read_text())['expected']['live']


def check(ok, description):
    if not ok:
        raise ValueError(description)


def rows(name):
    raw = (run / (name + '.jsonl')).read_text()
    check(not re.search(r'authorization|bearer |sk-[a-zA-Z0-9]{16,}|api_key|/Users/', raw, re.I), name)
    return [json.loads(line) for line in raw.splitlines()]


old, current = rows('v020'), rows('v030')
counts = [10, 25, 50, 75, 100]
check([r['chapters'] for r in old] == counts, '0.2.0 sample')
check([r['chapters'] for r in current[:-1]] == counts + [101], '0.3.0 sample')
for row in old:
    n = row['chapters']
    check(row['textBytes'] == n * 6000 and row['copiedChars'] == 1000 * n * (n - 1), 'baseline')
for row in current[:-1]:
    n = row['chapters']
    check(row['textBytes'] == n * 6000 and row['extractions'] == n, 'incremental')
    check(row['fullCopies'] == 0 and row['fragmentChars'] == 800 * (n - 1), 'fragments')
local = current[-1]['local']
check(local['reextracted'] == [2] and local['reviews'] == 0, 'word change')
check(local['blurbCalls'] == ['blurb'] and local['editFragment'] == 402, 'local input')
snapshot = old[-1]['snapshotBytes']
for field in ('compatibilityBytes', 'logicalBytes'):
    size = current[-3][field]
    check(0 < size < snapshot, field)
    print(field, size, f'{1 - size / snapshot:.2%} smaller')

trials = rows('trials')
check(sorted((r['n'], r['round']) for r in trials) ==
      [(n, i + 1) for n in policy['sizes'] for i in range(policy['rounds'])], 'trial coverage')
for n in policy['sizes']:
    worst = {}
    for op in ('save', 'read', 'diff'):
        pairs = [r[op] for r in trials if r['n'] == n]
        check(all(0 < median <= p95 for median, p95 in pairs), op)
        worst[op] = max(p95 for median, p95 in pairs)
        if n == 1000:
            check(worst[op] <= policy['max_ms'][op], op)
    print(n, 'worst P95 ms', worst)
crashes = rows('crash')
check([r['stage'] for r in crashes] == ['before', 'during', 'committed', 'received'], 'faults')
for record in crashes:
    times = record['restartAndRetryMs']
    check(record['n'] == 1000 and len(times) == 2 and
          all(0 < t <= policy['max_ms']['recovery'] for t in times), 'recovery')
print('max recovery ms', max(max(r['restartAndRetryMs']) for r in crashes))

browser = json.loads((run / 'browser.json').read_text())
check(browser['backupEqual'] and browser['active'] == [['work-a', 2]], 'migration')
check(browser['heads'] == [['work-a', 1, 3], ['work-a', 2, 1], ['work-b', 1, 3]], 'restore')
check(len(browser['steps']) == 6 and all(s[2:] == ['completed', 1] for s in browser['steps']), 'workflow')
manual = browser['noModel']
first, retry = manual['posts']
check(first['revision'] == retry['revision'] == 6 and not first['reused'] and
      retry['reused'] and retry['sameBodyAsFirst'] and
      manual['chapterVersions'] == manual['documentVersions'] == 2, 'lost response')

live = rows('live')
answers = [r for r in live if 'response' in r]
ids = list(range(1, 9))
check([r['call'] for r in live if 'call' in r] == sorted(r['response'] for r in answers) == ids,
      'provider calls')
check(live[-1]['result'] == 'completed' and live[-1]['calls'] == 8, 'live result')
check(all(r['status'] == 200 and r['model'] == 'deepseek-flash' for r in answers), 'responses')
out = {r['response']: json.loads(r['choices'][0]['message']['content']) for r in answers}
keys = out[4]['keys']
check(any(expected['requiredDocument'] in k for k in keys)
      and all(expected['irrelevantDocument'] not in k for k in keys), 'selection')
body = out[5]['body']
check(all(t not in body for t in expected['forbidden']), 'disclosure')
check(all(e['quote'] in body for e in out[8]['events']), 'chapter evidence')
usage = [sum(r['usage'][k] for r in answers)
         for k in ('prompt_tokens', 'completion_tokens', 'total_tokens')]
check(usage[0] + usage[1] == usage[2], 'token accounting')
print('provider tokens in/out/total', usage, 'chapter 3 excluding plan',
      sum(r['usage']['total_tokens'] for r in answers if r['response'] >= 4))
