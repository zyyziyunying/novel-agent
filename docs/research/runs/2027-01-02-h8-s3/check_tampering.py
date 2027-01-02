"""Challenge the decision rules directly, even when all three rounds are changed alike."""
from copy import deepcopy
import json
import sys

import verify as v
from story_checks import digest, encode


def reject(checker, data, change):
    bad = deepcopy(data)
    change(bad)
    try:
        checker(bad)
    except ValueError:
        return
    raise ValueError(f'accepted altered record: {change}')


def blind(row):
    packet = row['blind'][3]
    altered = json.loads(packet['wire'])
    altered['target'] = packet['target']
    packet['wire'] = encode(altered)
    packet['sha256'] = digest(altered)


def checks(stories, cross, paired, build, raw):
    v.story(stories)
    v.cross(cross)
    v.identity(build, raw)
    if not v.paired_checks.validate(paired)['passed']:
        raise ValueError('reference measurement failed')
    edits = [
        ('complete', ('automatic',), 1),
        ('complete', ('opened', 'jobs', 'r1'), 'consumed'),
        ('complete', ('attempts', 6, 'day'), '2027-01-02'),
        ('complete', ('attempts', 6, 'retryOf'), 'previous'),
        ('complete', ('attempts', 6, 'status'), 'unknown'),
        ('complete', ('frames', 3, 'input', 2, 'content'), '{}'),
        ('complete', ('g', 'reports', 0, 'use', 'reason'), ''),
        ('complete', ('g', 'reports', 1, 'sources'), ['v2']),
        ('complete', ('fresh', 'cited', 'chapter'), 100),
        ('complete', ('fresh', 'cited', 'version'), 'v2'),
        ('complete', ('fresh', 'fragment'), v.SPEC['oldFragment']),
        ('complete', ('fresh', 'reads', 0, 'serial'), 1),
        ('complete', ('accepted', 'body'), v.SPEC['newFragment']),
        ('complete', ('accepted', 'coverage'), 102),
        ('complete', ('factsAfter', 1, 'versionId'), 'v101'),
        ('complete', ('factsAfter', 1, 'value'), '守灯人'),
        ('complete', ('accepted', 'downstream'), '已改'),
        ('complete', ('rebuilt', 'reviews'), []),
        ('complete', ('usage', 'usdMicros', 'receipt'), 0),
        ('changed', ('veto',), ['checkpoint_busy']),
        ('changed', ('change', 'calls'), 1),
        ('registered', ('reviewAfterChange',), []),
        ('retry', ('attempts', 5, 'status'), 'settle'),
        ('abandon', ('g', 'jobs', 'r2'), 'consumed'),
        ('before', ('priorReceipt',), {}),
        ('after', ('kill', 'exit'), 0),
        ('after', ('accepted', 'versions'), 3),
        ('after', ('priorReceipt', 'request'), 'wrong'),
        ('control', ('stop', 'book', 'versions'), 2),
        ('control', ('revoke', 'goal'), 'active'),
        ('control', ('reject', 'proposal'), 'accepted'),
        ('undo', ('factsRestored', 1, 'value'), '守灯人'),
        ('undo', ('restored', 'reviews'), []),
    ]
    for name, path, value in edits:
        def mutate(rows):
            for row in rows:
                if row['id'] == name:
                    obj = row['result']
                    for key in path[:-1]:
                        obj = obj[key]
                    obj[path[-1]] = value
        reject(v.story, stories, mutate)
    reject(v.story, stories, lambda rows: rows.pop())
    probes = [
        lambda r: r['handoff'][0].update(result='received'),
        lambda r: r['handoff'][1]['generation'].__setitem__(1, 0),
        lambda r: r['handoff'][2].update(ref='lead/e1-1'),
        lambda r: r['handoff'][3]['jobs'].update(r1='ready'),
        lambda r: r['handoff'][9]['miss'].update(returned=1),
        lambda r: r['handoff'][10]['args'].update(stop='有依据即停'),
        lambda r: r['handoff'][11]['wires'].pop(),
        lambda r: r['blind'].pop(),
        lambda r: r['blind'][1].update(target=1),
        blind,
        lambda r: r['folded'][0]['dependencies99'].clear(),
        lambda r: r['folded'][0]['navigation'].clear(),
        lambda r: r['folded'][0]['controls'].reverse(),
        lambda r: r['folded'][0].update(valid=[True, True], commits=1, result='accepted'),
        lambda r: r['folded'][1].update(valid=[True, False], commits=0, result='draft_conflict'),
        lambda r: r['retry'].update(callbacks=2),
        lambda r: r['retry']['calls'][4].update(retryOf='lostA'),
        lambda r: r['retry'].update(reusable=True),
        lambda r: r['retry']['receipts'][1].update(cursor=20),
        lambda r: r['retry']['reportsAfter'].pop('r1'),
    ]
    for probe in probes:
        reject(v.cross, cross, lambda rows: [probe(r['result']) for r in rows])
    pairs = [
        lambda r: r.pop(),
        lambda r: r.reverse(),
        lambda r: r[1].update(sample=r[0]['sample']),
        lambda r: r[4].update(effects='0' * 64),
        lambda r: r[5].update(wires='0' * 64),
        lambda r: r[5].update(totalUs=1),
        lambda r: r[5].update(commits=447),
        lambda r: r[5].update(automatic=1),
        lambda r: r[5].update(progressRows=2),
        lambda r: r[5].update(progressWriteBytes=0),
    ]
    for probe in pairs:
        reject(v.paired_checks.validate, paired, probe)
    # Decision boundaries only. These simulated durations never enter metrics.
    for times, passed in [([800]*5+[1000], True), ([800]*4+[1000]*2, False),
                          ([801]*6, False)]:
        trial = deepcopy(paired)
        for r in trial:
            if r['turns'] != 112:
                continue
            total = 1000 if r['format'] == 10 else times[r['round']-1]
            r.update(openUs=1, statusUs=1, restoreUs=1, throughRestoreUs=3,
                     nextUs=total-3, totalUs=total)
        if v.paired_checks.validate(trial)['passed'] != passed:
            raise ValueError('incorrect performance threshold')
    for name in [*v.driver.BATCHES, 'paired']:
        reject(lambda m: v.identity(m, raw), build,
               lambda m: m['batches'][name].update(kernel=m['baseline']['kernel']))
    reject(lambda m: v.identity(m, raw), build, lambda m: m['batches'].pop('cross'))
    reject(lambda m: v.identity(m, raw), build, lambda m: m['batches']['story'].update(sha256='0'*64))
    return {'story': len(edits)+1, 'audit': len(probes), 'paired': len(pairs),
            'identity': len(v.driver.BATCHES)+3}


if __name__ == '__main__':
    if len(sys.argv) != 1:
        raise SystemExit('offline only')
    raw = {k: v.read(k) for k in [*v.driver.BATCHES, 'paired']}
    result = checks(*[v.records(raw[name]) for name in ('story', 'cross', 'paired')],
                    json.loads((v.HERE / 'build.json').read_bytes()), raw)
    print('PASS', sum(result.values()), 'mutations rejected', result)

