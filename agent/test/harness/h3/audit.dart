part of 'replay.dart';

// Count occurrences in the actual user messages. Only text-bearing pins
// count. A catalog, coverage line or identifier alone is not a second read.
List<Json> ranges(Json wire) {
  final out = <Json>[];
  void add(String key, int start, int end, String text) {
    same(end - start, text.length);
    out.add({'source': key, 'start': start, 'end': end, 'hash': digest(text)});
  }

  void visit(dynamic v) {
    if (v is List) {
      v.forEach(visit);
      return;
    }
    if (v is! Json) return;
    final version = v['versionId'] ?? v['version'];
    if (v['start'] != null && v['end'] != null) {
      final text = v['quote'] ?? v['body'] ?? v['text'];
      if (text != null) {
        if (version == 'visible') {
          final s = passage();
          same(s.visible['text'], text);
          add('prose/chapter8/v8', s.start, s.end, text);
        } else {
          final key = switch (version) {
            'visible-1' => 'prose/4/v4',
            'version-7' => 'prose/c/version-7',
            _ when v['document'] != null => 'doc/${v["document"]}',
            _ => '${v["source"] ?? "prose"}/${v["chapter"]}/$version',
          };
          add(key, v['start'], v['end'], text);
        }
      }
    }
    if (v['documentId'] != null && v['version'] is Json) {
      final String body = v['version']['body'];
      add(
        'doc/${jsonEncode([v["libraryId"], v["documentId"], version])}',
        0,
        body.length,
        body,
      );
    }
    v.values.forEach(visit);
  }

  visit(prompt(wire));
  return out;
}

Json audit(Json row, Json wires) {
  final String group = row['group'],
      id = row['id'],
      root = row['scope']['root'];
  final legacy = group == 'A' || group == 'B';
  check(['A', 'B', 'C', 'D'].contains(group), 'group');
  same(row['limits'], budget(id).json);
  final calls = (row['calls'] as List).cast<Json>();
  final charges = (row['charges'] as List).cast<Json>();
  final events = (row['events'] as List).cast<Json>();
  List<Json> of(String kind) => events.where((e) => e['kind'] == kind).toList();
  final jobs = of('spawn');
  final limits = budget(id);
  final pending = <String, Json>{}, finalised = <String>{}, tools = <String>{};
  int input = 0,
      output = 0,
      unknown = 0,
      held = 0,
      all = 0,
      units = 0,
      wireUnits = 0,
      userUnits = 0;
  final union = <String, Set<int>>{};
  final roles = <String, int>{};
  final seen = <String>{};
  final byRun = <String, List<Json>>{};
  final counts = <String, int>{};
  for (final c in calls) {
    check(seen.add(c['id']), 'duplicate dispatch');
    final Json wire = wires[c['wire']];
    same(digest(wire), c['wire']);
    same(wire['model'], 'deepseek-flash');
    same(wire['thinking'], {'type': 'disabled'});
    check(!jsonEncode(wire).contains(forbidden), 'private input');
    final user = prompt(wire);
    byRun.putIfAbsent(c['run'], () => []).add(user);
    roles.update(c['role'], (n) => n + 1, ifAbsent: () => 1);
    wireUnits += jsonEncode(wire).length;
    userUnits += jsonEncode(user).length;
    final spans = ranges(wire);
    same(spans, c['ranges']);
    for (final r in spans) {
      final int a = r['start'], b = r['end'];
      units += b - a;
      final set = union.putIfAbsent(r['source'], () => {});
      for (var i = a; i < b; i++) {
        set.add(i);
      }
    }
  }
  for (final (i, event) in events.indexed) {
    same(i + 1, event['id']);
    final Json data = event['data'];
    final String run = event['run'];
    final key = data['id'];
    if (event['kind'] == 'tool') {
      check(tools.add(key), 'duplicate tool');
      counts.update(data['name'], (n) => n + 1, ifAbsent: () => 1);
      continue;
    }
    if (!['reserve', 'settle'].contains(event['kind'])) continue;
    final c = calls.singleWhere((c) => c['id'] == key);
    same(c['run'], run);
    if (event['kind'] == 'reserve') {
      check(!pending.containsKey(key), 'duplicate reserve');
      final Json w = wires[c['wire']];
      final List messages = w['messages'];
      same(data['wire'], digest(messages));
      same(
        data['input'],
        utf8.encode(jsonEncode(messages)).length + 32 * messages.length,
      );
      same(data['output'], w['max_tokens']);
      if (!legacy) same(data['binding']['role']['role'], c['role']);
      pending[key] = data;
      final child = run != root;
      check(
        pending.length + (child ? limits.keepRequests : 0) <= limits.requests,
        'request cap',
      );
    } else {
      check(
        pending.containsKey(key) && finalised.add(key),
        'orphan or double settlement',
      );
      same(c['usage'], [data['input'], data['output']]);
      same(c['usage'], [100, 20]);
      input += data['input'] as int;
      output += data['output'] as int;
    }
    same(data['input'] + data['output'], data['cost']);
    all +=
        (data['cost'] as int) -
        (event['kind'] == 'settle' ? pending[key]!['cost'] as int : 0);
    check(all <= limits.amount, 'amount');
  }
  same(pending.length, calls.length);
  same(charges.length, calls.length + tools.length);
  for (final key in {...pending.keys, ...tools}) {
    final charge = charges.singleWhere((e) => e['id'] == key);
    if (tools.contains(key)) {
      same([charge['status'], charge['cost']], ['tool', 0]);
      continue;
    }
    final c = calls.singleWhere((c) => c['id'] == key);
    final settled = finalised.contains(key);
    same(charge['run'], c['run']);
    same(charge['status'], settled ? 'settled' : 'unknown');
    if (!settled) {
      check(
        c.containsKey('usage') && c['usage'] == null && c['http'] != 200,
        'missing unknown',
      );
      unknown++;
      held += pending[key]!['cost'] as int;
    } else {
      same(c['http'], 200);
    }
    final bill = settled
        ? of('settle').singleWhere((e) => e['data']['id'] == key)['data']
        : pending[key];
    for (final key in ['input', 'output', 'cost']) {
      same(charge[key == 'input' ? 'units' : key], bill[key]);
    }
  }
  same(all, input + output + held);
  final Json r = row['result'];
  final d = group == 'D';
  final paired = d && ordered.contains(id);
  final n = paired
      ? 2
      : d && ['contend', 'late-child', 'risk'].contains(id)
      ? 1
      : 0;
  same(jobs.length, n);
  same(
    row['redelivery'],
    paired
        ? 2
        : d && id == 'risk'
        ? 1
        : 0,
  );
  same(
    row['reused'],
    ['tide-retry', 'interrupt', 'recover'].contains(id) ? 2 : 1,
  );
  final expectedStatus = switch (id) {
    'tide-retry' || 'recover' => 'retry',
    'change' || 'late-child' => 'stale',
    'revoke' || 'stop' => 'stopped',
    'interrupt' => 'unknown',
    'denied' || 'loop' => 'failed',
    'contend' when d => 'failed',
    'missing' || 'one-missing' => 'partial',
    'pair' || 'reverse' || 'preset' when !d => 'partial',
    _ => 'first',
  };
  same(row['status'], expectedStatus);
  same(unknown, ['tide-retry', 'interrupt', 'recover'].contains(id) ? 1 : 0);
  final String requirement = switch (id) {
    'short' => 'forbidden',
    _ when cases[id] == independent => 'independent',
    'preset' => 'preset',
    _ => 'optional',
  };
  if (legacy) {
    final source = frozen[id == 'tide-retry' ? 'B-retry' : group];
    same(row['scope']['request'], source['request']);
    same(row['reads'], source['reads']);
    same(
      [for (final c in calls) c['role']],
      [for (final a in source['attempts']) a['role']],
    );
    for (final key in r.keys) {
      same(r[key], source[key]);
    }
    same(row['revision'], [7, 8]);
    if (id == 'tide-retry') {
      same(calls[2]['http'], 429);
      same(calls.last['wire'], calls[2]['wire']);
    }
  } else {
    final inputs = byRun[root]!;
    final first = inputs.first;
    same(first['goal'], id == 'tide-edit' ? tide['instruction'] : cases[id]!);
    same(first.containsKey('collaboration'), d && id != 'short');
    same(digest(first['selection']), row['scope']['candidate']);
    same(of('attached').single['data'], row['scope']);
    same(byRun.length, 1 + n);
    if (expectedStatus == 'partial') same(r['kind'], 'ask');
    if (['first', 'retry'].contains(expectedStatus)) {
      same(
        r['kind'],
        ['tide-edit', 'recover', 'short'].contains(id) ? 'replace' : 'answer',
      );
      same(r['inputDigest'], digest(inputs.last));
      same(r['text'], calls.last['response']['text']);
      same(r['refs'], calls.last['response']['refs']);
    }
    if (paired) {
      final runs = [for (final e in jobs) e['run']];
      same(runs.toSet().length, 2);
      same([
        for (final e in of('report')) e['run'],
      ], id == 'reverse' ? runs.reversed.toList() : runs);
      same([for (final e in of('consumed')) e['run']], runs);
      same(of('received').length, 2);
      same(byRun[runs.first]!, byRun[runs.last]!);
      final spec = jobs.first['data']['spec'];
      same(spec['grant'], jobs.last['data']['spec']['grant']);
      for (final run in runs) {
        final child = byRun[run]!;
        same(child.length, 2);
        check(!child.first.containsKey('collaboration'), 'nested');
        if (id != 'preset') {
          same(spec['mode'], 'fresh');
          same(child.first['history'], []);
          for (final word in [
            independent,
            '哪一处动静',
            '先想到门外',
            '先注意到敲门',
            'SECRET',
            'lead/',
          ]) {
            check(!jsonEncode(child).contains(word), 'leak $word');
          }
        }
      }
      if (id == 'one-missing') {
        same(of('report').last['data']['report']['kind'], 'missing');
      } else {
        final reports = observed(inputs.last, 'wait');
        same(reports.length, 2);
        same(r['refs'], [
          for (final o in reports) o['report']['evidence'].single['ref'],
        ]);
        for (final o in reports) {
          final pin = o['report']['evidence'].single;
          same([pin['quote'], pin['version']], [unique, 'v4']);
          same(o['candidate'], row['scope']['candidate']);
        }
        if (id == 'preset') {
          same(spec['preset'], 'evidence-v1');
          same(reports.first['report']['text'], reports.last['report']['text']);
        } else {
          same(r['text'], '先注意到敲门节奏。 / 先想到门外是哥哥。');
        }
      }
    }
    if (delayed.contains(id)) {
      same(r['reason'], id == 'revoke' ? 'revoked' : 'targetChanged');
      same(row['controls'].single['version'], id == 'revoke' ? 2 : 8);
      check(of('consumed').isEmpty && !r.containsKey('preview'), 'stale');
      if (n > 0) same(of('late').length, 1);
      final invalid = of('invalidated').single['id'];
      check(
        of('reserve').every((e) => e['id'] < invalid) &&
            of('settle').last['id'] > invalid,
        'late',
      );
    }
    switch (id) {
      case 'risk' || 'safe':
        final hit = observed(inputs.last, 'read').single['matches'].single;
        same(hit['quote'], id == 'risk' ? unique : shared);
        check(r['text'].contains(id == 'risk' ? '弱化' : '保留'), 'recommendation');
        same(r['refs'], [
          hit['ref'],
          if (n == 1)
            observed(
              inputs.last,
              'wait',
            ).single['report']['evidence'].single['ref'],
        ]);
        if (n == 1) {
          final child = byRun[jobs.single['run']]!;
          same(child.first['history'], []);
          check(!jsonEncode(child).contains(riskGoal), 'risk leak');
          same(of('consumed').length, 1);
        }
      case 'stop':
        same([r['kind'], tools.length], ['stop', 0]);
      case 'short':
        same(
          [calls.length, tools.length, r['preview']],
          [1, 0, passage().replace('门响了。')],
        );
      case 'unique' || 'shared' || 'missing' || 'enough' || 'injection':
        final read = observed(inputs.last, 'read').single;
        if (id == 'missing') {
          check(read['gap'] != null && read['matches'].isEmpty, 'gap');
        } else {
          same(
            read['matches'].single['quote'],
            id == 'shared'
                ? shared
                : id == 'injection'
                ? injection
                : unique,
          );
          same(r['refs'], ['r1', if (id == 'shared') 'r1-2']);
          check(
            r['text'].contains(id == 'shared' ? '保留节奏' : '泄露身份'),
            'evidence',
          );
        }
      case 'none' || 'before' || 'after':
        final known = id == 'before';
        final m = observed(inputs.last, 'knowledge').single['matches'];
        same(m.length, known ? 1 : 0);
        if (known) {
          same(
            [m.single['quote'], m.single['chapter'], m.single['observer']],
            [sample['edits']['witness'], 3, '林舟'],
          );
        }
        same(r['refs'], [if (known) 'r1']);
        same(jsonEncode(inputs).contains('陈默'), known);
        check(
          !jsonEncode(inputs).contains('阿岚') &&
              r['text'].contains('不能据此认笔迹') &&
              r['text'].contains(known ? '可转述' : '未知'),
          'cutoff',
        );
        same(counts, {'knowledge': 1, 'skill': 1});
      case 'trial':
        final List trial = jsonDecode(
          observed(inputs.last, 'search').single['matches'].single['quote'],
        )['试算'];
        same(trial[3]['条件'], [
          ['主角相信死亡', 'planned'],
        ]);
        check(
          jsonEncode(trial[4]['条件']).contains('["死亡","missing"]'),
          'missing condition',
        );
        same(r['refs'], ['r1']);
      case 'interrupt':
        same([calls.length, r['reason']], [1, 'requestLimit']);
        check(calls.single['http'] == null, 'transport');
      case 'recover':
        same(calls.first['http'], 429);
        same(calls.first['wire'], calls.last['wire']);
      case 'contend':
        if (d) same([calls.length, r['reason']], [3, 'requestLimit']);
      case 'denied':
        same([r['reason'], tools.length], ['denied', 0]);
      case 'loop':
        same([r['reason'], tools.length], ['noProgress', 1]);
    }
  }
  if (id.startsWith('tide-')) {
    same(
      r[legacy ? 'candidate' : 'preview'],
      tideSelection().replace(fragment),
    );
    if (!legacy) {
      same(r['refs'], ['r1', 'r1-2']);
      final hits = observed(byRun[root]!.last, 'search').single['matches'];
      same(
        [for (final m in hits) m['quote']],
        [tide['original'], tide['setting']],
      );
    }
  }
  final uniqueUnits = union.values.fold(0, (n, s) => n + s.length);
  return {
    'requirement': requirement,
    'jobs': n,
    'roles': roles,
    'tools': counts,
    'attempts': calls.length,
    'children': calls.length - byRun[root]!.length,
    'unique': uniqueUnits,
    'repeat': units - uniqueUnits,
    'userOther': userUnits - units,
    'envelope': wireUnits - userUnits,
    'input': input,
    'output': output,
    'unknown': unknown,
    'held': held,
    'knownCost': input + output,
    'kv': null,
    'localObjectHits': null,
  };
}

Json summarize(Json rows) {
  final result = <String, dynamic>{};
  for (final group in ['A', 'B', 'C', 'D']) {
    final subset = rows.values.where((v) => v['record']['group'] == group);
    int sum(String field) =>
        subset.fold(0, (n, v) => n + (v['metrics'][field] as int));
    final outcomes = {
      for (final s in [
        'first',
        'retry',
        'failed',
        'partial',
        'stopped',
        'stale',
        'unknown',
      ])
        s: subset.where((v) => v['record']['status'] == s).length,
    };
    final delivered = outcomes['first']! + outcomes['retry']!;
    result[group] = {
      'tasks': subset.length,
      'outcomes': outcomes,
      'qualified': delivered,
      'zero': subset.where((v) => v['metrics']['jobs'] == 0).length,
      for (final field in [
        'attempts',
        'children',
        'jobs',
        'unique',
        'repeat',
        'userOther',
        'envelope',
        'input',
        'output',
        'knownCost',
        'held',
        'unknown',
      ])
        field: sum(field),
      'perQualified': {
        for (final field in ['attempts', 'knownCost', 'held', 'unknown'])
          field: delivered == 0 ? null : sum(field) / delivered,
      },
    };
  }
  return result;
}

void verify(Json data) {
  same(data['schema'], 'h3-1');
  final Json rows = data['rows'], wires = data['wires'];
  same(rows.keys.toList(), matrix.toList());
  final used = <String>{};
  for (final key in matrix) {
    final entry = rows[key], r = entry['record'];
    same(key, '${r["group"]}/${r["id"]}');
    same(audit(r, wires), entry['metrics']);
    same(digest([key, r]), entry['binding']);
    for (final c in r['calls']) {
      used.add(c['wire']);
    }
  }
  same(used.toList()..sort(), wires.keys.toList()..sort());
  same(data['summary'], summarize(rows));
  for (final id in cases.keys) {
    final c = rows['C/$id']['record'], d = rows['D/$id']['record'];
    same(c['scope'], d['scope']);
    same(c['limits'], d['limits']);
    Json initial(dynamic row) =>
        prompt(wires[row['calls'].first['wire']])..remove('collaboration');
    same(initial(c), initial(d));
    if (id == 'short') same(c['calls'], d['calls']);
  }
  same(
    rows['D/pair']['record']['result'],
    rows['D/reverse']['record']['result'],
  );
}
