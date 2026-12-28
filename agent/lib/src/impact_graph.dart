part of 'sqlite_library.dart';

String _output(String point, String outcome) =>
    impactId('result', [point, outcome]);
String _targetPlan(String version) => 'plan:$version';

/// Replay the validity of assertions separately from the events that are
/// printed in the manuscript. A questionable event keeps its quotation.
class _ImpactGraph {
  _ImpactGraph(this.store, this.work, {String? trial}) {
    for (final row in store._db.select(
      'SELECT version,status,data FROM plans WHERE work=? ORDER BY first, rowid',
      [work],
    )) {
      final p = ChapterPlan.fromJson(_json(row['data']));
      versions[p.version] = p;
      if (row['status'] == 'selected') selected[p.point] = p;
      for (final output in p.outcomes) {
        outputs[_output(p.point, output)] = (p.point, output);
      }
    }
    actual.addAll(selected.values.map((p) => p.version));
    for (final row in store._db.select(
      '''SELECT number FROM impact_base WHERE work=? AND gap IS NOT NULL
       UNION SELECT number FROM impact_reviews WHERE work=? AND decision IS NULL AND json_extract(data,'\$.target')='gap' ''',
      [work, work],
    )) {
      uncertain.add(row['number'] as int);
    }
    if (trial != null) {
      final candidate = store._plan(work, trial);
      selected[candidate.point] = candidate;
    }
    for (final row in store._db.select(
      "SELECT * FROM impact_rules WHERE work=? AND status='active' ORDER BY id",
      [work],
    )) {
      (rules[row['target']] ??= []).add({...row});
    }
    for (final row in store._db.select(
      '''SELECT p.data FROM impact_proofs p JOIN active_nodes a
        ON a.work=p.work AND a.node=p.node WHERE p.work=? ORDER BY a.number,p.idx''',
      [work],
    )) {
      final e = _json(row['data']);
      events.add(e);
      byAnchor[e['anchor']] = e;
    }
    for (final row in store._db.select(
      '''SELECT l.plan,l.outcome,a.number,p.data FROM outcome_links l
        JOIN active_nodes a ON l.work=a.work AND l.node=a.node
        JOIN impact_proofs p ON p.work=l.work AND p.node=l.node AND p.idx=l.event
        WHERE l.work=?''',
      [work],
    )) {
      (links[(row['plan'] as String, row['outcome'] as int)] ??= []).add(
        _json(row['data']),
      );
    }
    for (final e in events) {
      final checks = conditions(e['anchor'], e['number'], offset: e['start']);
      eventChecks[e['anchor']] = checks;
      if (checks.any((c) => c['status'] == 'missing')) {
        conflicts[e['anchor']] = checks
            .where((c) => c['status'] == 'missing')
            .toList();
      }
      _apply(e);
    }
  }
  final actual = <String>{};
  final uncertain = <int>{};
  final SqliteLibrary store;
  final String work;
  final versions = <String, ChapterPlan>{}, selected = <String, ChapterPlan>{};
  final rules = <String, List<Json>>{}, conflicts = <String, List<Json>>{};
  final events = <Json>[];
  final eventChecks = <String, List<Json>>{};
  final byAnchor = <String, Json>{};
  final outputs = <String, (String, String)>{};
  final links = <(String, int), List<Json>>{};
  final _history = <String, List<Json>>{};
  final _slots = <String, String>{};

  void _apply(Json e) {
    _slots[e['fact']] = e['slot'];
    (_history[e['slot']] ??= []).add(e);
  }

  Iterable<Json> _support(String fact, int number, int? offset) sync* {
    final history = _history[_slots[fact]];
    if (history == null) return;
    for (final e in history.reversed) {
      if (e['number'] > number ||
          e['number'] == number && (offset == null || e['end'] > offset)) {
        continue;
      }
      if (e['operation'] == 'remove' || e['fact'] != fact) break;
      yield e;
    }
  }

  List<Json> conditions(String target, int number, {int? offset}) {
    final result = <Json>[];
    for (final r in rules[target] ?? const <Json>[]) {
      final mode = r['mode'], source = r['source'];
      if (mode == 'outcome') continue;
      final fact = r['fact'];
      final eligible = _support(
        fact,
        number,
        offset,
      ).where((e) => mode != 'via' || e['proof'] == source).toList();
      final good = eligible
          .where(
            (e) =>
                !uncertain.contains(e['number']) &&
                !conflicts.containsKey(e['anchor']),
          )
          .toList();
      final ok = mode == 'absent' ? eligible.isEmpty : good.isNotEmpty;
      final paths = <List<String>>[];
      if (!ok) {
        for (final e in eligible) {
          for (final c in conflicts[e['anchor']] ?? const <Json>[]) {
            for (final path in c['paths'] as List) {
              paths.add([...List<String>.from(path), target]);
            }
          }
        }
        if (paths.isEmpty) paths.add([source, target]);
      }
      result.add({
        'rule': r['id'],
        'source': source,
        'type': r['type'],
        'mode': mode,
        'label': r['label'],
        'status': ok ? 'met' : 'missing',
        'paths': paths,
        if (good.isNotEmpty) 'support': good.first,
        'reason': ok
            ? '条件成立'
            : switch (mode) {
                'absent' => '该事实已提前成立',
                'via' => '指定的获知途径或原文依据已失效',
                _ => eligible.isEmpty ? '此前没有有效依据' : '前置事件尚有矛盾',
              },
      });
    }
    return result;
  }

  final _plans = <String, Json>{};
  Json evaluate(ChapterPlan p, {Set<String> visiting = const {}}) {
    if (_plans[p.version] case final Json known) return known;
    final target = _targetPlan(p.version);
    final checks = conditions(target, p.first);
    final chain = {...visiting, p.point};
    void prerequisite(String point, String outcome) {
      final upper = selected[point];
      final index = upper?.outcomes.indexOf(outcome) ?? -1;
      final source = _output(point, outcome);
      final support = index < 0
          ? null
          : (links[(upper!.version, index)] ?? <Json>[])
                .where(
                  (e) =>
                      e['number'] < p.first &&
                      !uncertain.contains(e['number']) &&
                      !conflicts.containsKey(e['anchor']),
                )
                .firstOrNull;
      String status = 'missing', reason = '原规划结果已被移除或前序安排不存在';
      final paths = <List<String>>[];
      if (support != null) {
        status = 'met';
        reason = '已有实际事件支持';
      } else if (upper != null && index >= 0) {
        if (chain.contains(point) || upper.first >= p.first) {
          reason = '依赖循环或前提晚于目标';
        } else {
          final prev = evaluate(upper, visiting: chain);
          if (prev['status'] == 'missing') {
            reason = '前置规划的必要条件有缺口';
            for (final c in prev['checks']) {
              for (final path in c['paths'] as List) {
                paths.add([...List<String>.from(path), target]);
              }
            }
          } else if (upper.last > store.covered(work)) {
            status = 'planned';
            reason = '前序已有安排，尚无实际证据';
          } else {
            reason = '已写前序没有实现该结果';
          }
        }
      }
      if (status != 'met' && paths.isEmpty) paths.add([source, target]);
      checks.add({
        'label': outcome,
        'mode': 'outcome',
        'source': source,
        'number': upper?.first,
        'support': ?support,
        'status': status,
        'reason': reason,
        'paths': paths,
      });
    }

    final explicit = <String>{};
    for (final rule in rules[target] ?? const <Json>[]) {
      if (rule['mode'] != 'outcome') continue;
      final (point, label) = outputs[rule['source']]!;
      explicit.add(point);
      prerequisite(point, label);
    }
    for (final version in p.dependencies) {
      final prev = versions[version]!;
      if (explicit.contains(prev.point)) continue;
      for (final label in prev.outcomes) {
        prerequisite(prev.point, label);
      }
    }
    final missing = checks.any((c) => c['status'] == 'missing');
    return _plans[p.version] = {
      'target': target,
      'version': p.version,
      'point': p.point,
      'first': p.first,
      'last': p.last,
      'title': p.title,
      'requires': p.requires,
      'checks': checks,
      'status': missing
          ? 'missing'
          : checks.any((c) => c['status'] == 'planned')
          ? 'planned'
          : 'met',
      'outcomes': [
        for (final o in p.outcomes) {'id': _output(p.point, o), 'label': o},
      ],
    };
  }

  /// Provisional, deliberately conservative. Traverses only declared edges.
  List<String> affected(Iterable<String> initial) {
    final pending = initial.toSet();
    final found = <String>{};
    while (pending.isNotEmpty) {
      final batch = {...pending};
      pending.clear();
      for (final entry in rules.entries) {
        if (entry.value.any((r) => batch.contains(r['source'])) &&
            found.add(entry.key)) {
          if (byAnchor[entry.key] case final Json e) {
            pending.addAll([e['fact'], e['proof']]);
          }
          for (final p in selected.values.where(
            (p) => _targetPlan(p.version) == entry.key,
          )) {
            pending.addAll(p.outcomes.map((o) => _output(p.point, o)));
          }
        }
      }
      for (final p in selected.values) {
        if (p.dependencies.any(
              (id) => versions[id]!.outcomes.any(
                (o) => batch.contains(_output(versions[id]!.point, o)),
              ),
            ) &&
            found.add(_targetPlan(p.version))) {
          pending.addAll(p.outcomes.map((o) => _output(p.point, o)));
        }
      }
    }
    return found.toList();
  }
}
