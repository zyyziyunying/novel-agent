"""Replay only the two archived H6 successes through the S5 offline ledger."""

import hashlib
import json
import sys
import tempfile
from collections import Counter
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
sys.path.insert(0, str(ROOT / 'tool/s5'))
from ledger import Ledger, safe_run


def digest(value):
    data = json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(',', ':'))
    return hashlib.sha256(data.encode()).hexdigest()


def verify(plan, folder):
    signature = plan.pop('digest')
    name = plan['batch']
    result = json.loads((HERE / f'{name}.json').read_text())
    assert signature == digest(plan) == result['plan']
    assert not plan['liveInputVerified'] and plan['retries'] == 0
    for record in [plan, result]:
        assert record['live'] is False and record['mode'] == 'mock'
        assert 'H6_PRIVATE_CANARY' not in str(record)
    assert result['complete'] and result['stopped'] is None
    assert result['unknown'] == result['heldMicroCny'] == 0
    assert result['heldInputTokens'] == result['heldOutputTokens'] == 0
    tasks = {task['id']: task for task in plan['tasks']}
    assert list(tasks) == list(result['outcomes'])
    attempts = result['attempts']
    assert len(attempts) == {'l0': 2, 'l1': 30}[name]
    assert len(set(a['id'] for a in attempts)) == len(attempts)
    counts = Counter(a['root'] for a in attempts)
    assert set(counts) == set(tasks)
    assert plan['perMillion'] == {'hit': .04, 'miss': 2, 'output': 8}
    assert plan['model'] == 'deepseek-flash' and plan['currency'] == 'CNY'
    n = sum(t['requests'] for t in tasks.values())
    assert n == plan['requests'] == (2 if name == 'l0' else 54)
    assert plan['inputTokens'] == n * plan['inputPerCall']
    assert plan['outputTokens'] == n * plan['outputPerCall']
    cap = 2 * plan['inputPerCall'] + 8 * plan['outputPerCall']
    assert n * cap == plan['worstMicroCny'] <= plan['maxMicroCny']
    directory = safe_run(folder / 'evaluations', name, create=True)
    # The deadline here applies only to local replay. No live authorization.
    ledger = Ledger(directory / 'ledger.sqlite', signature, {
        'maxRequests': n, 'maxOutputTokens': plan['outputTokens'],
        'maxMicroCny': plan['maxMicroCny'], 'maxRetries': 0,
        'deadline': 4102444800, 'models': [plan['model']], 'allowUnpriced': False,
    })
    try:
        pending = []
        for a in attempts:
            task = tasks[a['root']]
            assert counts[a['root']] <= task['requests']
            assert digest(task['bindings'][a['role']]) == a['binding']
            assert 0 < a['bound'] <= plan['inputPerCall'] and a['reserved'] == cap
            r = a['response']
            assert a['status'] == 'ok' and r['http'] == 200 and r['modelMatched']
            assert r['finish'] == 'stop' and 0 <= r['elapsedMs'] < plan['callMs']
            pending.append(ledger.reserve(a['id'], plan['model'], plan['outputPerCall'], cap))
        assert ledger.totals()['heldMicroCny'] == cap * len(pending)
        assert ledger.totals()['heldOutputTokens'] == len(pending) * plan['outputPerCall']
        inputs = 0
        for key, a in zip(pending, attempts):
            u = a['usage']
            assert 0 <= u['cached'] <= u['input'] <= plan['inputPerCall']
            assert 0 <= u['reasoning'] <= u['output'] <= plan['outputPerCall']
            inputs += u['input']
            cost = (u['cached'] + 24) // 25 + (u['input'] - u['cached']) * 2 + 8 * u['output']
            assert cost == u['microCny']
            ledger.finish(key, 'success', a, output=u['output'], cost=cost)
        totals = ledger.totals()
        assert totals['microCny'] == result['knownMicroCny']
        assert inputs == result['inputTokens'] <= plan['inputTokens']
        assert totals['outputTokens'] == result['outputTokens']
        assert totals['overruns'] == totals['unpriced'] == totals['inFlight'] == 0
        assert totals['heldMicroCny'] == totals['heldOutputTokens'] == 0
        if name == 'l1':
            for key, out in result['outcomes'].items():
                assert out['children'] == (2 if key == 'D/pair' else 0)
                assert len(out['actions']) <= plan['toolCap']
            pair = result['outcomes']['D/pair']
            assert len(set(pair['consumed'])) == 2 and pair['reports'] == ['observation'] * 2
            assert result['outcomes']['C/pair']['kind'] == 'ask'
        print(name, signature, len(attempts), 'mock calls,', totals['microCny'], 'mock microCny')
    finally:
        ledger.close()


if __name__ == '__main__':
    if not __debug__:
        raise SystemExit('Run without -O')
    plans = [json.loads(line) for line in (HERE / 'plans.jsonl').read_text().splitlines()]
    assert [p['batch'] for p in plans] == ['l0', 'l1']
    local = ROOT / '.local'
    local.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=local) as directory:
        for plan in plans:
            verify(plan, Path(directory))
