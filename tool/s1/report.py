"""Check completeness, reproduce decision metrics. No database packages needed."""
import hashlib
import json
import math
import statistics
import sys
from pathlib import Path

DIR = Path(__file__).resolve().parent
RUN = Path(sys.argv[1]) if len(sys.argv) == 2 else DIR.parents[1] / '.local/s1'


def require(ok, label):
    if not ok:
        raise ValueError(label)


def lines(name):
    return [json.loads(line) for line in (RUN / name).read_text().splitlines()]


def verify_script(name, checksum):
    require(hashlib.sha256((DIR/name).read_bytes()).hexdigest() == checksum, name)


def median(rows, *keys):
    def value(row):
        for key in keys:
            row = row[key]
        return row
    return statistics.median(map(value, rows))


def main():
    header, *trials = lines('trials.jsonl')
    cfg = json.loads((DIR/'protocol.json').read_text())
    require(header['protocol'] == cfg, 'unexpected protocol')
    for name, sha in header['scripts'].items():
        verify_script(name, sha)
    expected = [(size, r, b) for size in cfg['sizes'] for r in range(1, cfg['rounds']+1)
                for b in ('AB' if r % 2 else 'BA')]
    require([(t['chapters'], t['trial'], t['backend']) for t in trials] == expected,
            'missing trials or wrong order')
    for row in trials:
        n = row['chapters']
        require(row['versions'] == n*11 and row['history_checks'] == n*33, 'history')
        require(len(row['branches']) == 3 and row['elapsed_s'] < 1800, 'trial')
        for key in ('save', 'read', 'diff'):
            samples = row['samples_ms'][key]
            require(len(samples) == cfg['samples'] and min(samples) >= 0, key)
            p95 = sorted(samples)[math.ceil(.95*len(samples))-1]
            require(p95 == row[key]['p95'] and statistics.median(samples) == row[key]['median'], key)
            if n == 1000:
                require(p95 <= cfg['max_ms'][key], 'p95 '+key)
    base = lines('baseline.jsonl')
    require([b['chapters'] for b in base] == [10,25,50,75,100], 'baseline size')
    for r in base:
        n = r['chapters']
        require(r['snapshotBytes'] == r['diskBytes'] < r['getBytes'] < r['postBytes']
                and r['copiedChars'] == n*(n-1)*1000, 'baseline')
    require(base[-1]['diskBytes'] == 33330910, 'baseline mismatch')
    cases = json.loads((RUN/'verify.json').read_text())
    verify_script('verify.py', cases['script'])
    crashes = lines('crash.jsonl')
    for row in crashes:
        verify_script('crash.py', row['script'])
    print('stages: drafts, revised, compacted, branched (allocated bytes)')
    for n in cfg['sizes']:
        matches = [r for r in trials if r['chapters'] == n]
        require(len({r['corpus'] for r in matches}) == 1, 'corpus')
        for b in 'AB':
            group = [r for r in matches if r['backend'] == b]
            print(n,b,'median of p95', [median(group,k,'p95') for k in ('save','read','diff')],
                  'disk',[median(group,k,'allocated') for k in ('initial','built','compact','forked')],
                  'times',[median(group,k) for k in ('initial_ms','edit_ms','reopen_ms')],
                  'maintenance', median(group,'maintenance','ms'))
    for b in 'AB':
        t = cases[b]
        require(t['T2']['next_number'] == 12 and t['T2']['metadata_body_reads'] == 0
                and t['T3-typo'] == [] and t['T3-fact'] == [2,3]
                and t['T5']['decisions'] == 1 and 'missing' in t['T7'], b)
        for version in ('legacy', 'extended'):
            require(t[version]['equal'] and t[version]['backup_preserved'] and
                    t[version]['sample'] == cases['A'][version]['sample'], version)
        fault = [r for r in crashes if r['backend'] == b]
        stages = ['before','transaction','before_reply','ack']
        if b == 'B':
            stages.extend(['journal','git','committed'])
            require({'external','divergence'} <= t['T7'].keys(), 'external')
        require([r['phase'] for r in fault] == stages, 'crash cases')
        for r in fault:
            require((r['first'] == 'new') == (r['phase'] in ['committed','before_reply','ack']),
                    'invalid recovery state')
        worst = max(max(r['restart_ms'], r['second_ms']) for r in fault)
        require(worst <= cfg['max_ms']['recovery'], 'recovery')
        print(b, 'max recovery ms', worst)
    print('PASS:',len(trials),'trials,',len(crashes),'crash sites,',
          sum(t['history_checks'] for t in trials),'history reads')


if __name__ == '__main__':
    main()
