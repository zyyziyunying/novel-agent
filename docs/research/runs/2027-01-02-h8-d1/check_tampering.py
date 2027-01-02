"""Mutation tests for the D1 baseline and candidates. All edits stay in memory."""
import argparse
from collections import Counter
from copy import deepcopy
import gzip
import hashlib
import json
from pathlib import Path

if not __debug__:
    raise SystemExit('D1 checks require assertions. Run without -O.')

import firstcheck
import secondcheck
import thirdcheck
import wirecheck

HERE = Path(__file__).resolve().parent
CHECKS = dict(before=lambda rows: firstcheck.verify(rows, before=True),
              first=firstcheck.verify, second=secondcheck.verify, third=thirdcheck.verify)


def _read(folder, name):
    if folder is None:
        with gzip.open(HERE / f'{name}.jsonl.gz', 'rt', encoding='utf-8') as f:
            return [json.loads(line) for line in f]
    with (folder / f'{name}.jsonl').open(encoding='utf-8') as f:
        return [json.loads(line) for line in f]


def _digest(body):
    text = json.dumps(body, ensure_ascii=False, separators=(',', ':'))
    return hashlib.sha256(text.encode()).hexdigest()


def _system(row):
    # Disclose a future report, keeping the length and both receipts consistent.
    body = row['wires'][0]
    message = body['input'][0]
    future = '没有暴露姓名。'
    message['content'] = future + message['content'][len(future):]
    row['events'][1]['data']['wire'] = row['frames'][0]['wire'] = _digest(body)


def _child_schema(row):
    call = row['calls'][1]
    body = call['wire']
    choices = body['text']['format']['schema']['properties']['decision']['anyOf']
    item, = choices
    item['properties']['answer'] = item['properties'].pop('report')
    item['required'] = ['answer']
    session = row['sessions'][0]
    session['events'][4]['data']['wire'] = session['frames'][1]['wire'] = _digest(body)


def _unobserved(row):
    # No callback can contradict this forged reservation in D12-08.
    hold = row['end']['events'][-2]['data']
    body = row['bodies'].pop(hold['wire'])
    msg = body['input'][0]
    msg['content'] = '伪' + msg['content'][1:]
    hold['wire'] = _digest(body)
    row['bodies'][hold['wire']] = body


def _outer(row):
    row['frames'][0]['units'] += 1
    row['events'][1]['data']['units'] += 1
    row['budget']['input'] -= 1


def _cost(row):
    # Preserve the total and agreement of the session and goal counters.
    session = row['sessions'][0] if 'sessions' in row else row.get('end', row)
    for amounts in (session['totals'], session['budget']):
        amounts['paid'] += 1
        amounts['feeLeft'] -= 1


def _body(row):
    for label in ('decided', 'after'):
        row['observations'][label]['body'] += '选段外改写'


def _reject(check, rows, label):
    try:
        check(rows)
    except AssertionError:
        return
    except ValueError as exc:
        # secondcheck annotates individual assertion failures with case IDs.
        if not isinstance(exc.__cause__, AssertionError):
            raise
        return
    raise AssertionError(f'accepted mutation {label}')


def main(folder=None):
    runs = {name: _read(folder, name) for name in CHECKS}
    counts = Counter()

    def wires(data):
        return wirecheck.verify(data['first'], data['second'], data['third'])

    # A broken positive control must never be counted as a detected mutation.
    for name, check in CHECKS.items():
        check(runs[name])
    wires(runs)

    def change(name, key, label, edit, *, wire=False):
        rows = list(runs[name])
        positions = [i for i, r in enumerate(rows) if r['id'] == key]
        assert len(positions) == 3 and {rows[i]['round'] for i in positions} == {1, 2, 3}
        for i in positions:
            rows[i] = deepcopy(rows[i])
            edit(rows[i])
            assert rows[i] != runs[name][i], (key, label, 'ineffective edit')
        check = (lambda batch: wires({**runs, name: batch})) if wire else CHECKS[name]
        _reject(check, rows, (name, key, label))
        counts['wire' if wire else name] += 1

    for name, check in CHECKS.items():
        rows = runs[name]
        _reject(check, [rows[1], *rows[1:]], (name, 'substitute duplicate'))
        _reject(check, [*rows, rows[-1]], (name, 'extra row'))
        counts['coverage'] += 2
        change(name, rows[0]['id'], 'implicit dispatch', lambda r: r.update(automatic=1))
        change(name, rows[0]['id'], 'balanced overcharge', _cost)

    change('before', 'D01-05', 'hide original refusal', lambda r: r.update(error=None))
    change('before', 'D01-06', 'erase fixed scheduling', lambda r: r['actions'].clear())
    change('first', 'D01-06', 'misreport injected command', lambda r: r.update(error=None))
    change('first', 'D02-01', 'replace citation digest',
           lambda r: r['events'][3]['data']['observation']['matches'][0].update(digest='f'*64),
           wire=True)
    change('first', 'D03-01', 'substitute received report',
           lambda r: r['events'][13]['data']['observation']['report'].update(text='伪造意见'),
           wire=True)
    change('first', 'D04-03', 'attribute author load to actor',
           lambda r: r['events'][1]['data'].update(origin='lead'))
    change('first', 'D05-07', 'load twice', lambda r: r['probes'].update(reads=2))
    change('first', 'D03-01', 'system with matching receipts', _system, wire=True)
    change('first', 'D01-01', 'outer size with matching balance', _outer, wire=True)
    change('second', 'D06-03', 'child schema with matching receipts', _child_schema, wire=True)
    change('second', 'D07-03', 'restore private question',
           lambda r: r['calls'][2]['view'].update(goal='原句是否说明林舟亲眼见过陈默？'),
           wire=True)
    change('second', 'D07-05', 'invent historical transfer grant',
           lambda r: r.update(historyShare=True))
    change('second', 'D07-10', 'inflate folding budget',
           lambda r: r['sessions'][0]['events'][0]['data'].update(windowLimit=16384))
    change('second', 'D08-16', 'reverse disposition',
           lambda r: r['drafts'][0]['reports'][0]['use'].update(adopt=True))
    change('second', 'D09-11', 'outside selection', _body)
    change('second', 'D09-12', 'undo without memory',
           lambda r: r['observations']['after'].update(memory='wrong'))
    change('third', 'D10-15', 'reset goal requests',
           lambda r: r['end']['totals'].update(requests=2))
    change('third', 'D11-05', 'grant after deadline', lambda r: r['end'].update(owner=True))
    change('third', 'D12-07', 'drop unsent wire',
           lambda r: r['bodies'].pop(r['end']['events'][10]['data']['wire']), wire=True)
    change('third', 'D12-08', 'replace body and reservation index', _unobserved, wire=True)
    change('third', 'D12-08', 'retry unknown', lambda r: r['obs'].update(retry='sent'))
    change('third', 'D12-06', 'retain unsent hold',
           lambda r: r['obs']['recovered']['totals'].update(reserved=1))
    change('third', 'D12-12', 'drop delivered report',
           lambda r: r['obs']['recovered']['jobs'].update(r1='ready'))
    change('third', 'D12-24', 'duplicate manuscript', lambda r: r['end'].update(drafts=2))
    for n in range(1, 25):
        key = f'D12-{n:02d}'
        change('third', key, 'ordinary exit', lambda r: r['obs'].update(exit=0))
        change('third', key, 'different boundary',
               lambda r: r['obs']['cut'].update(hook='other'))
    return dict(counts, total=sum(counts.values()))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--data', type=Path, help='Directory with uncompressed *.jsonl files')
    print(json.dumps(main(parser.parse_args().data), sort_keys=True))
