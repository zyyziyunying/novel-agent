"""Check the saved offline replay or compare fresh rows with the frozen run."""
import json
import math
import sys
from collections import defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
GOLDEN = HERE.parents[3] / 'agent/test/harness/h7/e255bbd.json'
LIMITS_US = {'basisUs': 5000, 'catalogUs': 2000, 'buildUs': 10000}
SIZES = ('wire', 'projection', 'fixed', 'catalog', 'history', 'tail',
         'observations', 'references')
SCALES = {(100, 5), (100, 20), (100, 80), (500, 20), (1000, 20), (1000, 80)}
RESULTS = dict(private='answer', share='answer', citation='invalidCitation',
               report='invalidReport', cancel='cancelled',
               correct='targetChanged', revoke='revoked')


def trajectories(path):
    golden = json.loads(GOLDEN.read_text())
    traces = json.loads(path.read_text())
    assert traces == json.loads((HERE / 'trajectories.json').read_text())
    assert set(traces) == {'full', 'aliases', 'lastTwo'}
    for mode, cases in traces.items():
        assert set(cases) == set(RESULTS)
        for name, actual in cases.items():
            base = golden['share' if name == 'share' else 'private']
            expected = dict(base, result=RESULTS[name])
            for key, value in expected.items():
                if mode == 'full' or key not in ('sha256', 'bytes'):
                    assert actual[key] == value, (name, mode, key)
            # Child projections remain identical, including their order.
            for key in ('sha256', 'bytes'):
                assert actual[key][9:] == expected[key][9:]
            assert len(actual['bytes']) == len(expected['bytes'])
        print(mode, cases['private']['bytes'][:9])


def read(path):
    return [json.loads(line) for line in path.read_text().splitlines()]


def stable(row):
    return {k: v for k, v in row.items() if k not in LIMITS_US and k != 'sample'}


def check_group(chapters, n, group):
    assert [(r['sample'], r['turn']) for r in group] == [
        (s, t + 1) for s in range(3) for t in range(n)]
    for i, row in enumerate(group):
        assert stable(row) == stable(group[i % n])
    if n == 80:
        expected = {
            100: [(2, 8626), (5, 16831), (11, 33246)],
            1000: [(2, 8657), (5, 16880), (11, 33331)],
        }
        for cap, crossing in zip((8192, 16384, 32768), expected[chapters]):
            first = next(r for r in group[:n] if r['wire']['units'] > cap)
            assert (first['turn'], first['wire']['units']) == crossing
    warm = {}
    for key, limit in LIMITS_US.items():
        values = sorted(r[key] for r in group[n:])
        warm[key] = values[math.ceil(len(values) * .95) - 1]
        assert warm[key] <= limit, (chapters, n, key, warm[key], limit)
    print(chapters, n, max(r['wire']['units'] for r in group),
          sum(r['wire']['units'] for r in group[:n]),
          sum(r['appendedBytes'] for r in group[:n]),
          [group[0][k] for k in LIMITS_US], list(warm.values()))


def rounds(path):
    frozen = read(HERE / 'rounds.jsonl')
    rows = read(path)
    assert len(frozen) == len(rows) == 675
    groups = defaultdict(list)
    for ref, r in zip(frozen, rows):
        assert stable(r) == stable(ref) and r['sample'] == ref['sample']
        assert r['heads'] == r['chapters']
        assert r['catalogBytes'] == r['catalog']['bytes']
        assert r['trigger'] == 'full' and r['readUnits'] == 4000
        assert len(r['sha256']) == 64 and int(r['sha256'], 16) > 0
        assert all(type(r[k]) is int and r[k] >= 0 for k in LIMITS_US)
        assert r['appendedBytes'] > 0
        for key in SIZES:
            assert r[key]['bytes'] >= r[key]['units'] > 0
        assert (r['wire']['units'] > r['projection']['units'] >
                r['history']['units'] > r['observations']['units'] >
                r['references']['units'])
        groups[r['chapters'], r['turns']].append(r)
    assert set(groups) == SCALES
    for (chapters, n), group in groups.items():
        check_group(chapters, n, group)


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) not in (1, 3):
        raise SystemExit('python3 -B verify.py [rounds.jsonl trajectories.json]')
    trajectories(Path(sys.argv[2]) if len(sys.argv) == 3 else HERE / 'trajectories.json')
    rounds(Path(sys.argv[1]) if len(sys.argv) == 3 else HERE / 'rounds.jsonl')
    print('PASS')
