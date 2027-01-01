"""Rebuild the H7.5 repeated search, including the rejected second H8 decision."""
from paired import H, R, same, number, units, digest, encode


def check(row, ferry, actions, stages, modern):
    passages = []
    for n in (2, 4, 5, 6, 7):
        detail = (ferry['testimony'] if n == 2 else
                  f'第{n}幅画上的陈默只是同名。传言他亲眼读过信中笔迹，未获证实。')
        text = ('潮' * 300 + detail).ljust(900, '雨')
        passages.append((H.prose(n, f'v{n}', text, 192, 639), H.slice16(text, 192, 639)))
    session = dict(grants=['read', 'memory', 'delegate', 'edit'], instruction=ferry['question'],
                   observer=None, target=1, permission=1)
    catalog = [H.location(pin) for pin, _ in passages]
    deadline = 10000
    events = row['events']
    cursor = last = paid = spent = output = 0
    tools = 12
    history = []

    def event(run, kind, data):
        nonlocal cursor, last
        e = events[cursor]
        cursor += 1
        assert last <= number(e['at']) < deadline
        last = e['at']
        same(e, dict(seq=cursor, run=run, at=last, kind=kind, data=data), 'repeat ' + kind)

    event('lead', 'start', dict(start=0, until=deadline, limit=10,
                                **({'windowLimit': 16384} if modern else {})))
    start = last
    limit = 2 if modern else 10
    assert len(row['wire']) == limit
    for i, wire in enumerate(row['wire']):
        run = stages[i] if stages[i] in ('r2', 'r1') else 'lead'
        child = run != 'lead'
        d = actions[i]
        ms = number(wire['time'])
        at = events[cursor]['at']
        assert deadline - at <= ms <= deadline - last
        tail = dict(decisions=10-i, tools=tools, readUnitsPerQuery=4096, time=ms)
        outer = H.make_task(session, catalog, child)
        task = dict(outer, scope=dict(kind='prose', first=1, last=100, until=100)) if modern else outer
        prefix = [] if child else history
        if i >= 3 and not child:
            nav = dict(rule='closed-reads-1', first=1, last=1, tool='search',
                       scanned=history[0]['observation']['scanned'], truncated=False)
            prefix = [dict(navigationOnly=nav), *history[1:]]
        size = H.wire_units(outer, prefix, tail, child)
        actual = H.wire_units(task, prefix, tail, child)
        assert max(actual, size) <= 16384
        view = digest(dict(task, history=prefix, remaining=dict(tail, time=0)))
        same(wire, dict(stage=stages[i], run=run, units=actual, view=view, time=ms,
                        normalized=actual-len(str(ms))+1), 'repeat wire ' + str(i))
        reserved = dict(action=i+1, units=size)
        if modern:
            reserved.update(request=i+1, inner=actual, ranges=[], view=view, at=at, until=deadline,
                            charge=actual+4*2048, originalUnits=i*5*447, hydratedUnits=0,
                            remaining=tail, visible=[f'lead/e1-{j}' for j in range(1, 6)] if i else [])
        event(run, 'reserve', reserved)
        event(run, 'sent', {})
        cost = units(encode(d))
        assert cost <= 2048
        output += cost
        spent += size
        paid += actual + cost*4
        if modern and i == 1:
            event(run, 'invalid', dict(output=cost))
            break
        data = dict(decision=d, output=cost)
        if i < 2:
            obs = H.observation(d, passages, i + 1)
            pins = [dict(p, ref=h['ref']) for (p, _), h in zip(passages, obs['matches'], strict=True)]
            data.update(private=True, observation=dict(obs, matches=pins))
        elif d['kind'] == 'delegate':
            obs = (dict(run=f'r{i-1}') if i in (2, 3)
                   else dict(run=d['args']['run'], report=actions[i-2]))
            data['observation'] = obs
        if 'observation' in data:
            tools -= 1
            history.append(dict(decision=d, observation=obs))
        event(run, 'settle', data)
        if child:
            event(run, 'received', {})
        if d['kind'] == 'ask':
            reply = dict(author='保留姓名，说明只是听说。')
            event(run, 'reply', reply)
            history.extend([dict(decision=d), reply])
    assert cursor == len(events)
    budget = dict(requests=10-limit, input=1000000-spent, output=200000-output,
                  tools=tools, held=0, unknown=0)
    if modern:
        budget.update(activeMs=last-start, waitMs=0, paid=paid, reserved=0,
                      unknownCost=0, feeLeft=R.LIMIT['fee']-paid)
    else:
        # Frozen team ran with four decimal digits for the remaining time.
        delta = sum(len(str(f['time'])) - 4 for f in row['wire'])
        same(dict(budget, input=budget['input']+delta), H.PRIOR['team']['budget'],
             'H7.5 timer-normalized budget')
    return budget
