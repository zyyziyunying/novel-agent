"""Project the pre-fix rerun onto the original review's smaller observation set."""


def clock(row, _):
    out = dict(mode=row['mode'], recover='ready', used=row['prior']['activeMs'],
               floor=row['clockFloor'], stop=row['closure']['stop'], correction=row['correction'],
               step=row['step'], totals=row['after'], calls=row['calls'],
               automatic=row['automatic'], revision=row['revision'])
    out['correctionAtRollback' if row['id'] == 'C04' else 'cancel'] = row['control']
    return out


def reply(row, name):
    mode, test = name.split('/')
    start = row['before']
    out = dict(mode=mode, test=test, exit=row['cuts'][0]['exit'], last=start['events'][-1],
               cursor=start['cursor'], linked=start['linked'], revision=row['revision'],
               automatic=row['automatic'])
    if 'restore' in row:
        out['explicit'] = row['restore']
    if mode == 'sameID':
        result = row['replay']
        out.update(reuse=row['reuse'], controlResults=row['final']['controlIds'],
                   stepResults=row['final']['stepIds'], replay=result.get('blocked', result.get('phase')))
    else:
        b = row['branch']
        out.update(branch=b['initial'], step=b['step'], inherited=b['occurrences'] == 1,
                   inView=start['answers'][0] in b['goal'], goal=b['goal'])
    return out


def order(row, name):
    out = dict(point=name.split('/')[0], exit=row['cuts'][0]['exit'],
               before=row['before']['totals'], events=row['before']['events'],
               newStep=row['step'], after=row['old']['totals'])
    for field in ['recoverFirst', 'priorRestore', 'change', 'freshOwner', 'oldRestore',
                  'oldReopen', 'freshRestore', 'calls', 'revision']:
        if field in row:
            out[field] = row[field]
    if 'retry' in row:
        out['newRetry'] = row['retry']
    return out


def verify(plan, before, read, same):
    for group, project in [('clocks', clock), ('answers', reply), ('reserves', order)]:
        rows = read('audit', project.__name__)
        expected = [project(r, plan[group][r['id']]) for r in before[group]
                    if int(r['id'][1:]) <= plan['auditPrefixes'][r['id'][0]]]
        assert len(rows) == len(expected)
        for original, rerun in zip(rows, expected, strict=True):
            same(original, rerun)
    print('PASS 63 original audit records matched pre-fix replay')
