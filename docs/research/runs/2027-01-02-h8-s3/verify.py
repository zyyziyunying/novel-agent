"""Check raw observations or rerun on new synthetic sites. No external input paths."""
import argparse
import gzip
from hashlib import sha256
import importlib.util
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile

import audit_checks
import paired_checks
import story_checks

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
sys.path.insert(0, str(ROOT / 'agent/tool'))
import h8_integrated as driver
import h8d1

SPEC = json.loads((HERE / 'cases.json').read_bytes())
STORIES = ['complete', 'retry', 'abandon', 'changed', 'registered', 'before', 'after', 'control', 'undo']
S1, S2 = driver.S1, driver.S2


def check(value, label):
    if not value:
        raise ValueError(label)


def module(folder):
    spec = importlib.util.spec_from_file_location('check_' + folder.name, folder / 'verify.py')
    validator = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(validator)
    return validator


def records(raw):
    return [json.loads(line) for line in raw.splitlines()]


def read(name, folder=HERE):
    # Previous outputs have a frozen, byte-identical reference. Keep only
    # their observed digest and count here. New runs use the actual outputs.
    if folder == HERE:
        if name in driver.BASE:
            return driver.reference(name)
        if name != 'paired':
            return gzip.decompress((HERE / (name + '.jsonl.gz')).read_bytes())
    return (folder / (name + '.jsonl')).read_bytes()


def assembly(build):
    # Reconstruct the complete selected files, including shared agent/lib,
    # rather than just checking the new overlay templates.
    check(build['inputs'] == driver.inputs(), 'workspace inputs')
    with tempfile.TemporaryDirectory(dir=driver.LOCAL, prefix='s3-verify-') as tmp:
        top = Path(tmp)
        for arm in ['baseline', 'candidate']:
            work = top / arm
            driver.prepare(work, old=arm == 'baseline')
            files = {str(p.relative_to(work)): driver.checksum(p)
                     for p in (work / 'agent').rglob('*.dart')}
            check(files == build[arm]['assembled'], arm + ' source map')
            check(re.fullmatch(r'[a-f0-9]{64}', build[arm]['kernel']), arm + ' kernel')
        # Compare unmodified production sources of the S2 assembly with the
        # candidate. Only the test driver has additional parts.
        control = top / 'control'
        driver.h8_resume.assemble(control)
        runtime = {str(p.relative_to(control)): driver.checksum(p)
                   for p in (control / 'agent/lib').rglob('*.dart')}
        check(runtime == {k: v for k, v in build['candidate']['assembled'].items()
                          if k.startswith('agent/lib/')}, 'runtime modified')
        names = json.loads((S1 / 'baseline.json').read_bytes())
        d1 = top / 'd1'
        d1.mkdir()
        h8d1.assemble(d1, 'review')
        src = d1 / 'agent/lib/src'
        check(all(driver.checksum(src / name) == sha for name, sha in names.items()), 'D1 baseline')
        size = module(S2).footprint()
        size['d1'] = sum(len((src / name).read_bytes().splitlines())
                         for name in [*names, 'openai_context.dart'])
        size['candidate'] = size['s2']
        size['runtimeFiles'] = len(runtime)
        check((size['d1'], size['s1'], size['candidate']) == (8446, 7220, 6348), 'active sources')
        return size


def identity(build, data):
    current = build['candidate']['kernel']
    other = build['baseline']['kernel']
    check(current != other and set(data) == set(build['batches']) ==
          {*driver.BATCHES, 'paired'}, 'batch membership')
    for mode, raw in data.items():
        expected = dict(kernel=current, sha256=sha256(raw).hexdigest(), rows=len(raw.splitlines()))
        if mode == 'paired':
            expected['baseline'] = other
        check(expected == build['batches'][mode], 'batch mismatch ' + mode)
        if mode in driver.BASE:
            check(raw == driver.reference(mode), 'prior task outcome ' + mode)


def story(rows):
    check(list(SPEC['story']) == STORIES and SPEC['rounds'] == 3 and SPEC['format'] == 11,
          'story plan')
    check([(r['round'], r['id']) for r in rows] ==
          [(n, key) for n in range(1, 4) for key in STORIES], 'story matrix')
    check([r['result'] for r in rows] == [r['result'] for r in rows[:9]] * 3,
          'story behavior varied')
    details = {}
    for row in rows[:9]:
        which, result = row['id'], row['result']
        if which == 'control':
            check(set(result) == {'reject', 'stop', 'revoke'}, 'control scenarios')
        for path, item in (result.items() if which == 'control' else [(which, result)]):
            details[path] = story_checks.validate(item, path, SPEC)
    kills = sum('kill' in r['result'] for r in rows)
    check(kills == 9, 'story interruptions')
    return dict(groups=len(rows), kills=kills, perRound=details)


def cross(rows):
    check([(r['round'], r['id']) for r in rows] == [(n, 'cross') for n in (1, 2, 3)],
          'missing cross-check')
    observations = [r['result'] for r in rows]
    check(observations == observations[:1] * 3, 'cross-check varied')
    for row in observations:
        audit_checks.validate(row)
    h = [i for row in observations for i in row['handoff']]
    return dict(rounds=len(rows), blocked=sum(i['result'] == 'privateMaterial' for i in h),
                allowed=sum(i['result'] == 'received' for i in h),
                blindFrames=sum(len(row['blind']) for row in observations),
                folds=sum(len(row['folded']) for row in observations),
                retryCallbacks=sum(row['retry']['callbacks'] for row in observations))


def verify(folder):
    build = json.loads((folder / 'build.json').read_bytes())
    raw = {name: read(name, folder) for name in (*driver.BATCHES, 'paired')}
    identity(build, raw)
    size = assembly(build)
    batches = {k: records(v) for k, v in raw.items()}
    short = module(S1).evaluate(batches['s1'], batches['review'])
    scans = module(S2).validate(batches['run'], batches['supplement'])
    timed = paired_checks.validate(batches['paired'])
    spec = SPEC['paired']
    check(timed['passed'] and timed['threshold'] == dict(turns=112, minimumSavingsPct=spec['minimumSavingsPct'],
                                                        minimumWins=spec['minimumWins'])
          and spec['steps'] == [2, 40, 112] and spec['rounds'] == 6, 'recovery threshold')
    return dict(footprint=size, commonInputs=short, s2=scans, story=story(batches['story']),
                cross=cross(batches['cross']), paired=timed)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--rerun', action='store_true')
    parser.add_argument('--detail', action='store_true')
    args = parser.parse_args()
    driver.LOCAL.mkdir(exist_ok=True)
    check(driver.LOCAL.resolve() == driver.LOCAL, 'temporary root')
    for folder in [HERE, S1, S2, HERE.parent / '2027-01-02-h8-d1']:
        for line in (folder / 'SHA256SUMS').read_text().splitlines():
            sha, path = line.split('  ', 1)
            check(driver.checksum(ROOT / path) == sha, path)
    summary = verify(HERE)
    check(summary == json.loads((HERE / 'metrics.json').read_bytes()), 'archived summary')
    if args.rerun:
        name = subprocess.check_output([sys.executable, '-B', ROOT / 'agent/tool/h8_integrated.py', 'run'],
                                       cwd=ROOT, stdin=subprocess.DEVNULL, text=True).strip()
        check(re.fullmatch(r'\.local/h8s3-run-[a-z0-9_]+', name), 'unexpected run directory')
        fresh = ROOT / name
        summary = verify(fresh)
        for mode in driver.BATCHES:
            check(read(mode, fresh) == read(mode), 'behavior changed in ' + mode)
        print(name)
    print('PASS S3 single candidate, four regression batches, 3 cross rounds, 27 story groups, 18 pairs')
    if args.detail:
        print(json.dumps(summary, ensure_ascii=False, sort_keys=True))


if __name__ == '__main__':
    main()
