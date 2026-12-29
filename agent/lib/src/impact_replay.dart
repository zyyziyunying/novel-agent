part of 'sqlite_library.dart';

extension ImpactReplay on SqliteLibrary {
  /// Rebind the *same* manuscript events, never old state snapshots. The
  /// checkpoint is recomputed by _commitNode against the new prefix.
  List<Occurrence>? _reuse(String w, int n, String version, String text) {
    final row = _db.select(
      'SELECT node FROM impact_base WHERE work=? AND number=?',
      [w, n],
    ).firstOrNull;
    if (row == null) return null;
    final old = _node(w, row['node']);
    if (!_intact(w, old) ||
        old.basis.versionId != version ||
        old.basis.ruleVersion != _rule) {
      return null;
    }
    final delta = _db.select(
      'SELECT 1 FROM impact_base WHERE work=? AND number<? AND changed=1 LIMIT 1',
      [w, n],
    ).isNotEmpty;
    if (delta && !_verified(w, old)) return null;
    final result = <Occurrence>[];
    for (final event in old.events) {
      try {
        event.evidence.verify(text);
      } on FormatException {
        return null;
      }
      final deps = <String>{};
      for (final dep in event.dependencies) {
        final prior = _node(w, dep);
        final current = _active(w, prior.number);
        if (current == null) return null;
        // A candidate at node granularity cannot assert that a removed
        // passage is still there. Exact author rules are checked separately.
        if (_factsKey(_node(w, current)) == _factsKey(prior)) deps.add(current);
      }
      result.add(
        Occurrence.fromJson({...event.toJson(), 'dependencies': deps.toList()}),
      );
    }
    return result;
  }

  String _factsKey(ChapterNode node) => jsonEncode([
    for (final e in node.events)
      [e.key, e.value, e.operation, e.actors, e.evidence.text],
  ]);

  String _dependencyKey(String w, ChapterNode node) => jsonEncode([
    for (final e in node.events)
      [
        for (final id in e.dependencies)
          [for (final p in _proofs(w, id)) p['proof']],
      ],
  ]);

  void _indexedNode(String w, ChapterNode node, bool reused) {
    _indexProofs(w, node);
    _compareNode(w, node, reused);
  }

  bool _intact(String w, ChapterNode node) {
    final rows = _proofs(w, node.basis.id);
    if (rows.length != node.events.length) return false;
    for (final (i, e) in node.events.indexed) {
      final p = rows[i];
      if (p['fact'] != factId(w, e) ||
          p['text'] != e.evidence.text ||
          p['start'] != e.evidence.start ||
          p['end'] != e.evidence.end ||
          p['slot'] != e.key ||
          p['operation'] != e.operation) {
        return false;
      }
    }
    return true;
  }

  // A surviving substring is insufficient when the surrounding statement
  // changes, for example “知道” becoming “不知道”.
  bool _changedContext(String w, ChapterNode old, ChapterNode next) {
    List<String> clauses(ChapterNode node) {
      final text = body(w, node.basis.chapterId, node.basis.versionId);
      final stops = RegExp(r'[。！？；\n]');
      return [
        for (final event in node.events)
          text.substring(
            event.evidence.start == 0
                ? 0
                : text.lastIndexOf(stops, event.evidence.start - 1) + 1,
            switch (text.indexOf(stops, event.evidence.end)) {
              -1 => text.length,
              final end => end,
            },
          ),
      ];
    }

    return jsonEncode(clauses(old)) != jsonEncode(clauses(next));
  }

  void _compareNode(String w, ChapterNode node, bool reused) {
    final n = node.number;
    final row = _db.select(
      'SELECT node FROM impact_base WHERE work=? AND number=?',
      [w, n],
    ).firstOrNull;
    if (row == null) return;
    final old = _node(w, row['node']);
    final delta = _db.select(
      'SELECT 1 FROM impact_base WHERE work=? AND number<? AND changed=1 LIMIT 1',
      [w, n],
    ).isNotEmpty;
    final intact = _intact(w, old);
    final emptyEvidence =
        node.events.isEmpty &&
        old.events.isEmpty &&
        old.basis.versionId != node.basis.versionId;
    final sameFacts = _factsKey(node) == _factsKey(old);
    final contextChanged =
        sameFacts &&
        !emptyEvidence &&
        old.basis.versionId != node.basis.versionId &&
        _changedContext(w, old, node);
    final linksChanged =
        !reused &&
        sameFacts &&
        _dependencyKey(w, old) != _dependencyKey(w, node);
    final changed =
        !intact ||
        emptyEvidence ||
        !sameFacts ||
        contextChanged ||
        linksChanged;
    String? gap;
    if (delta && !_verified(w, old)) gap = '前序事实变化，本章缺少完整依赖核对，无法排除遗漏。';
    if (old.basis.versionId == node.basis.versionId && !reused && changed) {
      gap = '同版正文重新提取得到不同结果，需核对原文证据。';
    }
    if (linksChanged) gap = '提取结果依赖的原文来源变化，请重新核对事件依据。';
    if (contextChanged) gap = '引文所在语句已变化，提取结果却相同，请核对否定、主体或获知时点。';
    if (emptyEvidence) gap = '新旧版本均缺少可比对的事实证据，请人工核对改动。';
    if (!intact) gap = '原记忆的引文索引缺失或不一致，已扩大复查范围。';
    _db.execute(
      'UPDATE impact_base SET changed=?,gap=? WHERE work=? AND number=?',
      [changed ? 1 : 0, gap, w, n],
    );
    // A re-bound node must preserve explicit unlinks as well as authored links.
    if (!changed &&
        node.basis.id != old.basis.id &&
        (reused || node.basis.versionId != old.basis.versionId)) {
      final same = old.basis.versionId == node.basis.versionId;
      if (same) {
        _db.execute('DELETE FROM outcome_links WHERE work=? AND node=?', [
          w,
          node.basis.id,
        ]);
      }
      _db.execute(
        """INSERT OR IGNORE INTO outcome_links
       SELECT work,plan,outcome,?,event,reason FROM outcome_links WHERE work=? AND node=? AND (? OR reason='author')""",
        [node.basis.id, w, old.basis.id, same ? 1 : 0],
      );
    }
    final previous = _proofs(w, old.basis.id),
        current = _proofs(w, node.basis.id);
    final diff = {
      'removed': [
        for (final p in previous)
          if (!current.any((e) => e['proof'] == p['proof'])) p,
      ],
      'added': [
        for (final p in current)
          if (!previous.any((e) => e['proof'] == p['proof'])) p,
      ],
      'relocated': [
        for (final p in current)
          if (previous.any(
            (e) => e['proof'] == p['proof'] && e['start'] != p['start'],
          ))
            p,
      ],
    };
    _db.execute(
      'UPDATE impact_edits SET result=? WHERE work=? AND number=? AND result IS NULL',
      [jsonEncode(diff), w, n],
    );
  }

  void _recordConflicts(
    String w,
    _ImpactGraph graph,
    Iterable<Json> events,
    int epoch,
  ) {
    for (final e in events) {
      if (graph.conflicts[e['anchor']] case final List<Json> problems) {
        _reviewItem(
          w,
          e['number'],
          e['version'],
          epoch,
          e['anchor'],
          problems.map((c) => c['reason']).toSet().join('、'),
          problems,
          e,
        );
      }
    }
  }

  void _reviewItem(
    String w,
    int n,
    String version,
    int epoch,
    String target,
    String reason,
    List<Json> checks,
    Json? event,
  ) {
    final open = _db
        .select(
          '''SELECT id FROM impact_reviews WHERE work=? AND number=? AND version=? AND decision IS NULL
      AND json_extract(data,'\$.target')=?''',
          [w, n, version, target],
        )
        .firstOrNull;
    final key =
        open?['id'] ?? impactId('review', [w, epoch, n, version, target]);
    final data = {
      'id': key,
      'number': n,
      'version': version,
      'target': target,
      'reason': reason,
      'checks': checks,
      'event': event,
      'revision': epoch,
    };
    _db.execute(
      'INSERT OR REPLACE INTO impact_reviews VALUES(?,?,?,?,?,NULL)',
      [w, key, n, version, jsonEncode(data)],
    );
  }

  void _finishImpacts(String w, {bool keepReviews = false}) {
    final base = _db.select(
      'SELECT * FROM impact_base WHERE work=? ORDER BY number',
      [w],
    );
    if (base.isEmpty) return;
    final graph = _ImpactGraph(this, w);
    final root = base.first['number'] as int;
    final epoch = revision + 1;
    for (final row in base) {
      final n = row['number'] as int;
      final id = _active(w, n);
      if (id == null) throw _sourceChanged;
      final node = _node(w, id);
      final version = node.basis.versionId;
      final old = _node(w, row['node']);
      if (row['gap'] != null) {
        _reviewItem(w, n, version, epoch, 'gap', row['gap'], [], null);
      }
      _recordConflicts(w, graph, _proofs(w, id), epoch);
      // An authored requirement whose target can no longer be identified
      // stays visible until its disposition is reviewed.
      for (final p in _proofs(w, old.basis.id)) {
        if (!graph.byAnchor.containsKey(p['anchor']) &&
            graph.rules.containsKey(p['anchor'])) {
          _reviewItem(
            w,
            n,
            version,
            epoch,
            p['anchor'],
            '原受约束事件变化，请核对作者条件及新位置。',
            [],
            p,
          );
        }
      }
      if (!keepReviews && n > root && row['prior'] == 0 && !_hasIssue(w, n)) {
        _db.execute('UPDATE chapters SET review=0 WHERE work=? AND number=?', [
          w,
          n,
        ]);
      }
    }
    _retainReviews(w);
    _db.execute('DELETE FROM impact_base WHERE work=?', [w]);
  }

  List<String> nextBlockers(String w) {
    final next =
        (_db.select('SELECT count(*) AS n FROM chapters WHERE work=?', [
              w,
            ]).single['n']
            as int) +
        1;
    final plans = chosen(w, next).map(ChapterPlan.fromJson).toList();
    if (plans.isEmpty ||
        plans.every(
          (p) =>
              p.dependencies.isEmpty &&
              _db.select(
                "SELECT 1 FROM impact_rules WHERE work=? AND target=? AND status='active' LIMIT 1",
                [w, _targetPlan(p.version)],
              ).isEmpty,
        )) {
      return [];
    }
    final graph = _ImpactGraph(this, w);
    return [
      for (final p in plans)
        for (final check in graph.evaluate(p)['checks'])
          if (check['status'] != 'met')
            '第 $next 章「${p.title}」· ${check['label']} · ${check['reason']}（${p.version}）',
    ];
  }

  void guardNext(String w) {
    final blockers = nextBlockers(w);
    if (blockers.isNotEmpty) {
      throw LibraryFailure(
        'premise_missing',
        '${blockers.join("；")}。请先补充前提、改选计划或手写。',
      );
    }
  }

  Json impacts(String w, {String? trial}) {
    if (_db.select('SELECT 1 FROM works WHERE id=?', [w]).isEmpty) {
      throw const LibraryFailure('target_missing', '作品不存在。');
    }
    final graph = _ImpactGraph(this, w, trial: trial);
    final selected = graph.selected.values.toList()
      ..sort((a, b) => a.first.compareTo(b.first));
    final plans = [for (final p in selected) graph.evaluate(p)];
    final trialPlan = trial == null ? null : graph.versions[trial]!;
    final related = <String>{};
    if (trialPlan != null) {
      final key = trialPlan.point;
      related.add(key);
      for (final dep in trialPlan.dependencies) {
        related.add(graph.versions[dep]!.point);
      }
      for (final r
          in graph.rules[_targetPlan(trialPlan.version)] ?? const <Json>[]) {
        if (graph.outputs[r['source']] case final output?) {
          related.add(output.$1);
        }
      }
      final downstream = {key};
      var changed = true;
      while (changed) {
        changed = false;
        for (final p in selected) {
          if (downstream.contains(p.point)) continue;
          if (p.dependencies.any(
                (v) => downstream.contains(graph.versions[v]!.point),
              ) ||
              (graph.rules[_targetPlan(p.version)] ?? []).any(
                (r) => downstream.contains(graph.outputs[r['source']]?.$1),
              )) {
            changed = downstream.add(p.point) || changed;
            related.add(p.point);
          }
        }
      }
    }
    final open = _db.select(
      'SELECT * FROM impact_reviews WHERE work=? AND decision IS NULL ORDER BY number',
      [w],
    );
    return {
      'work': w,
      'trial': trial,
      'revision': revision,
      'covered': covered(w),
      'blockers': nextBlockers(w),
      'events': [
        for (final e in graph.events)
          {...e, 'checks': graph.eventChecks[e['anchor']]},
      ],
      'plans': plans,
      'related': [
        for (final p in plans)
          if (related.contains(p['point'])) p,
      ],
      'versions': [
        for (final p in graph.versions.values)
          {'plan': p.toJson(), 'selected': graph.actual.contains(p.version)},
      ],
      'conditions': [
        for (final r in _db.select(
          "SELECT * FROM impact_rules WHERE work=? AND status!='dismissed' ORDER BY rowid",
          [w],
        ))
          {...r},
      ],
      'changes': [
        for (final r in _db.select(
          'SELECT * FROM impact_edits WHERE work=? ORDER BY revision DESC LIMIT 30',
          [w],
        ))
          {
            'revision': r['revision'],
            'number': r['number'],
            ..._json(r['data']),
            'result': r['result'] == null ? null : _json(r['result']),
          },
      ],
      'reviews': [
        for (final r in open)
          {
            ..._json(r['data']),
            'pending':
                _active(w, r['number']) == null ||
                _pendingImpact(w, r['number']),
            'current': _db.select(
              'SELECT head FROM chapters WHERE work=? AND number=?',
              [w, r['number']],
            ).single['head'],
          },
      ],
      'chapters': [
        for (final r in _db.select(
          '''SELECT c.number,c.head,c.review,a.node FROM chapters c LEFT JOIN active_nodes a
        ON c.work=a.work AND c.number=a.number WHERE c.work=? ORDER BY c.number''',
          [w],
        ))
          {
            ...r,
            'verified': r['node'] != null && _verified(w, _node(w, r['node'])),
          },
      ],
    };
  }

  Future<Json> impactAdvice(
    String w,
    int expected,
    int number,
    String? trial,
    NovelModel? model, {
    String? requestId,
    GenerationSettings? modelSettings,
  }) async {
    final request = <String, dynamic>{
      'work': w,
      'revision': expected,
      'number': number,
      'trial': trial,
      'requestId': ?requestId,
      'modelSettings': ?modelSettings?.data,
    };
    return _derivedRequest(
      request,
      w,
      'impactAdvice',
      model,
      (scoped) => _advice(w, expected, number, trial, scoped),
    );
  }

  Future<Json> _advice(
    String w,
    int expected,
    int number,
    String? trial,
    NovelModel? model,
  ) async {
    if (revision != expected) throw _sourceChanged;
    if (model is! ImpactAdvisor) {
      throw const LibraryFailure('model_unavailable', '请先配置支持影响分析的模型。');
    }
    final page = impacts(w, trial: trial);
    final owner = _db.select(
      'SELECT id,head FROM chapters WHERE work=? AND number=?',
      [w, number],
    ).firstOrNull;
    if (trial == null && owner == null) {
      throw const FormatException('请选择已有章节或候选计划。');
    }
    if (trial != null && _plan(w, trial).first != number) {
      throw const FormatException('试算版本与章号不匹配。');
    }
    final events = List<Json>.from(page['events']);
    final plans = List<Json>.from(
      trial == null ? page['plans'] : page['related'],
    );
    final local = events.where((e) => e['number'] == number).toList();
    final changes = (page['changes'] as List)
        .where((e) => e['number'] == number)
        .take(1)
        .toList();
    final relevant = <String>{
      if (trial == null)
        for (final change in changes) ...List<String>.from(change['targets']),
      for (final e in local) e['anchor'],
      for (final p in plans)
        if (trial != null || p['first'] == number) p['target'],
    };
    final rules = [
      for (final r in page['conditions'])
        if (relevant.contains(r['target'])) r,
    ];
    final linked = events
        .where(
          (e) =>
              relevant.contains(e['anchor']) ||
              rules.any((r) => r['fact'] == e['fact']),
        )
        .toList();
    final input = <String, dynamic>{
      'number': number,
      'trial': trial,
      'work': w,
      if (trial == null && owner != null)
        'chapter': {
          'version': owner['head'],
          'body': body(w, owner['id'], owner['head']),
        },
      'changes': changes,
      'evidence': {
        ...local,
        ...linked,
        ...events.where((e) => e['number'] < number).toList().reversed.take(8),
      }.toList(),
      'conditions': rules,
      'plans': [
        for (final p in plans)
          if (relevant.contains(p['target'])) p,
      ],
      if (trial != null)
        'original': [
          for (final r in page['versions'])
            if (r['selected'] == true &&
                r['plan']['point'] == _plan(w, trial).point)
              r['plan'],
        ],
      'reviews': [
        for (final r in page['reviews'])
          if (r['number'] == number || relevant.contains(r['target'])) r,
      ],
    };
    final units = impactSystem.length + jsonEncode(input).length;
    if (units > model!.inputLimitFor(ModelRole.impactAdvice)) {
      throw const LibraryFailure('input_budget', '本次影响分析超过角色输入预算，请缩小范围。');
    }
    final last = covered(w);
    final head = _active(w, last);
    late ModelDraft draft;
    try {
      draft = await _attempt(
        'impactAdvice',
        ModelRole.impactAdvice,
        'chapter-$number',
        units,
        input,
        () => (model as ImpactAdvisor)
            .assessImpact(input)
            .timeout(const Duration(seconds: 90)),
      );
    } on Object {
      throw const LibraryFailure('model_failed', '影响分析未完成，正文和规划未变。');
    }
    if (revision != expected ||
        last != covered(w) ||
        head != _active(w, last)) {
      throw _sourceChanged;
    }
    return {
      'work': w,
      'number': number,
      'trial': trial,
      'input': input,
      'units': units,
      'usage': draft.usage,
      'advice': draft.body,
    };
  }
}
