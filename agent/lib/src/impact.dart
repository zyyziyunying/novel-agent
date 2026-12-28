part of 'sqlite_library.dart';

const _impactSchema = '''
CREATE TABLE IF NOT EXISTS impact_proofs(work TEXT,node TEXT,idx INTEGER,fact TEXT,anchor TEXT,proof TEXT,data TEXT,PRIMARY KEY(work,node,idx));
CREATE INDEX IF NOT EXISTS proof_history ON impact_proofs(work,fact);
CREATE TABLE IF NOT EXISTS impact_rules(work TEXT,id TEXT,target TEXT,source TEXT,fact TEXT,mode TEXT,type TEXT,label TEXT,origin TEXT,status TEXT,PRIMARY KEY(work,id));
CREATE INDEX IF NOT EXISTS rule_target ON impact_rules(work,target);
CREATE TABLE IF NOT EXISTS impact_verified(work TEXT,chapter TEXT,version TEXT,signature TEXT,PRIMARY KEY(work,chapter,version));
CREATE TABLE IF NOT EXISTS impact_base(work TEXT,number INTEGER,node TEXT,prior INTEGER,changed INTEGER,gap TEXT,PRIMARY KEY(work,number));
CREATE TABLE IF NOT EXISTS impact_edits(work TEXT,revision INTEGER,number INTEGER,data TEXT,result TEXT,PRIMARY KEY(work,revision,number));
CREATE TABLE IF NOT EXISTS impact_reviews(work TEXT,id TEXT,number INTEGER,version TEXT,data TEXT,decision TEXT,PRIMARY KEY(work,id));
CREATE TABLE IF NOT EXISTS impact_actions(work TEXT,revision INTEGER,data TEXT,PRIMARY KEY(work,revision));
''';

extension ImpactStorage on SqliteLibrary {
  void _installImpact() {
    final first = _db
        .select(
          "SELECT 1 FROM sqlite_master WHERE type='table' AND name='impact_proofs'",
        )
        .isEmpty;
    _db.execute(_impactSchema);
    if (first) {
      for (final row in _db.select(
        'SELECT work,data FROM nodes ORDER BY rowid',
      )) {
        _indexProofs(row['work'], ChapterNode.fromJson(_json(row['data'])));
      }
    }
  }

  List<Json> _proofs(String w, String node) => [
    for (final row in _db.select(
      'SELECT data FROM impact_proofs WHERE work=? AND node=? ORDER BY idx',
      [w, node],
    ))
      _json(row['data']),
  ];

  void _indexProofs(String w, ChapterNode node) {
    final b = node.basis;
    final counts = <String, int>{};
    for (final (i, event) in node.events.indexed) {
      final fact = factId(w, event);
      final ordinal = counts.update(fact, (i) => i + 1, ifAbsent: () => 1);
      final anchor = impactId('event', [
        w,
        b.chapterId,
        fact,
        event.operation,
        ordinal,
      ]);
      final proof = impactId('proof', [anchor, event.evidence.text]);
      final data = {
        'node': b.id,
        'number': node.number,
        'chapter': b.chapterId,
        'version': b.versionId,
        'event': i,
        'fact': fact,
        'anchor': anchor,
        'proof': proof,
        'slot': event.key,
        'operation': event.operation,
        'label':
            '${event.observer ?? "客观"} · ${event.subject} · ${event.property} · ${event.value}',
        ...event.evidence.toJson(),
      };
      _db.execute('INSERT INTO impact_proofs VALUES(?,?,?,?,?,?,?)', [
        w,
        b.id,
        i,
        fact,
        anchor,
        proof,
        jsonEncode(data),
      ]);
      // Node-level model references may name several different facts. Each
      // suggested relationship stays tentative until the author checks it.
      for (final dep in event.dependencies) {
        for (final source in _proofs(
          w,
          dep,
        ).where((s) => s['operation'] == 'set')) {
          _insertRule(
            w,
            anchor,
            source['fact'],
            source['fact'],
            'present',
            'cause',
            source['label'],
            'agent',
            'candidate',
          );
        }
      }
    }
  }

  void _insertRule(
    String w,
    String target,
    String source,
    String fact,
    String mode,
    String type,
    String label,
    String origin,
    String status,
  ) {
    final id = impactId('edge', [w, target, source, mode, type]);
    final args = [
      w,
      id,
      target,
      source,
      fact,
      mode,
      type,
      label,
      origin,
      status,
    ];
    if (status == 'candidate') {
      _db.execute(
        'INSERT OR IGNORE INTO impact_rules VALUES(?,?,?,?,?,?,?,?,?,?)',
        args,
      );
    } else {
      _db.execute(
        'INSERT OR REPLACE INTO impact_rules VALUES(?,?,?,?,?,?,?,?,?,?)',
        args,
      );
    }
  }

  void _inheritConditions(String w, ChapterPlan p) {
    final prev = _db.select(
      "SELECT version FROM plans WHERE work=? AND point=? AND status='selected'",
      [w, p.point],
    ).firstOrNull;
    if (prev == null) return;
    for (final r in _db.select(
      "SELECT * FROM impact_rules WHERE work=? AND target=? AND status='active'",
      [w, _targetPlan(prev['version'])],
    )) {
      _insertRule(
        w,
        _targetPlan(p.version),
        r['source'],
        r['fact'],
        r['mode'],
        r['type'],
        r['label'],
        r['origin'],
        'active',
      );
    }
  }

  String _signature(String w, ChapterNode node) {
    final links = _db.select(
      '''SELECT r.id,r.status FROM impact_rules r JOIN impact_proofs p ON p.work=r.work AND p.anchor=r.target
      WHERE p.work=? AND p.node=? AND r.status!='dismissed' ORDER BY r.id''',
      [w, node.basis.id],
    );
    return _digest(
      jsonEncode([
        for (final p in _proofs(w, node.basis.id)) p['proof'],
        for (final r in links) [r['id'], r['status']],
      ]),
    );
  }

  bool _verified(String w, ChapterNode node) {
    final row = _db.select(
      'SELECT signature FROM impact_verified WHERE work=? AND chapter=? AND version=?',
      [w, node.basis.chapterId, node.basis.versionId],
    ).firstOrNull;
    return row != null && row['signature'] == _signature(w, node);
  }

  void _validateRule(
    String w,
    Json j, {
    String origin = 'author',
    String status = 'active',
  }) {
    final graph = _ImpactGraph(this, w);
    final target = j['target'] as String, source = j['source'] as String;
    final event = graph.byAnchor[target];
    final plan = graph.versions.values
        .where((p) => _targetPlan(p.version) == target)
        .firstOrNull;
    if (event == null && plan == null) {
      throw const FormatException('目标必须属于本作品的当前事件或规划版本');
    }
    final mode = j['mode'];
    if (mode == 'outcome') {
      final outcome = graph.outputs[source];
      if (plan == null ||
          outcome == null ||
          !graph.versions.values.any(
            (p) =>
                p.point == outcome.$1 &&
                p.point != plan.point &&
                p.first < plan.first &&
                p.outcomes.contains(outcome.$2),
          )) {
        throw const FormatException('请指定其他前序规划的预期结果');
      }
      _insertRule(
        w,
        target,
        source,
        '',
        mode,
        j['type'],
        outcome.$2,
        origin,
        status,
      );
      return;
    }
    final candidates = graph.events.where(
      (e) =>
          e['operation'] == 'set' &&
          e[mode == 'via' ? 'proof' : 'fact'] == source,
    );
    if (candidates.isEmpty) throw const FormatException('请选择当前有原文依据的事实');
    final s = candidates.first;
    if (event != null &&
        mode != 'absent' &&
        (s['number'] > event['number'] ||
            s['number'] == event['number'] && s['end'] > event['start'])) {
      throw const FormatException('依赖证据必须早于目标事件');
    }
    _insertRule(
      w,
      target,
      source,
      s['fact'],
      mode,
      j['type'],
      s['label'],
      origin,
      status,
    );
  }

  void saveImpact(LibraryCommand c) => _transaction(() {
    final w = _target(c), j = c.payload;
    switch (c.operation) {
      case 'addCondition':
        _validateRule(w, j);
      case 'removeCondition':
      case 'decideCondition':
        final candidate = c.operation == 'decideCondition';
        final edge = _db.select(
          'SELECT * FROM impact_rules WHERE work=? AND id=? AND status=?',
          [w, j['id'], candidate ? 'candidate' : 'active'],
        ).firstOrNull;
        if (edge == null) {
          throw const LibraryFailure('version_conflict', '关系已变化，请刷新。');
        }
        _db.execute(
          '''DELETE FROM impact_verified WHERE work=? AND chapter IN
        (SELECT json_extract(data,'\$.chapter') FROM impact_proofs WHERE work=? AND anchor=?)''',
          [w, w, edge['target']],
        );
        if (candidate && j['accept']) {
          _validateRule(w, {...edge}, origin: 'evidence');
        } else {
          _db.execute(
            "UPDATE impact_rules SET status='dismissed' WHERE work=? AND id=?",
            [w, j['id']],
          );
        }
      case 'verifyDependencies':
        final node = _node(w, j['node']);
        if (_active(w, node.number) != node.basis.id) throw _sourceChanged;
        if (_db
            .select(
              """SELECT 1 FROM impact_rules r JOIN impact_proofs p ON p.work=r.work AND p.anchor=r.target
          WHERE p.work=? AND p.node=? AND r.status='candidate' LIMIT 1""",
              [w, node.basis.id],
            )
            .isNotEmpty) {
          throw const FormatException('请先确认或拒绝本章的候选依赖');
        }
        _db.execute('INSERT OR REPLACE INTO impact_verified VALUES(?,?,?,?)', [
          w,
          node.basis.chapterId,
          node.basis.versionId,
          _signature(w, node),
        ]);
      case 'resolveImpact':
        final issue = _db.select(
          'SELECT * FROM impact_reviews WHERE work=? AND id=? AND decision IS NULL',
          [w, j['id']],
        ).firstOrNull;
        if (issue == null) throw _sourceChanged;
        final number = issue['number'] as int;
        // A revision-bound disposition may refer to the amended text. Never
        // resolve against a stale report or an unfinished replay.
        final active = _active(w, number);
        if (active == null || _pendingImpact(w, number)) {
          throw const LibraryFailure('memory_stale', '请先完成本轮补建，再根据最新正文逐项复查。');
        }
        final current = _node(w, active).basis;
        _db.execute(
          'UPDATE impact_reviews SET decision=? WHERE work=? AND id=?',
          [
            jsonEncode({
              'reason': j['reason'],
              'version': current.versionId,
              'node': active,
            }),
            w,
            j['id'],
          ],
        );
        if (!_hasIssue(w, number)) {
          _db.execute(
            'UPDATE chapters SET review=0 WHERE work=? AND number=?',
            [w, number],
          );
        }
      default:
        throw const FormatException('未知影响操作');
    }
    if (c.operation == 'addCondition' ||
        c.operation == 'decideCondition' && j['accept'] == true) {
      final graph = _ImpactGraph(this, w);
      final target = c.operation == 'addCondition'
          ? j['target']
          : _db.select(
              'SELECT target FROM impact_rules WHERE work=? AND id=?',
              [w, j['id']],
            ).single['target'];
      if (graph.byAnchor.containsKey(target)) {
        _recordConflicts(
          w,
          graph,
          graph.events.where(
            (e) =>
                e['anchor'] == target ||
                (graph.conflicts[e['anchor']] ?? []).any(
                  (r) =>
                      (r['paths'] as List).any((path) => path.contains(target)),
                ),
          ),
          revision + 1,
        );
        _retainReviews(w);
      }
    }
    _db.execute('INSERT INTO impact_actions VALUES(?,?,?)', [
      w,
      revision + 1,
      jsonEncode({'operation': c.operation, ...j}),
    ]);
    _finish(c);
  });

  bool _hasIssue(String w, int n) => _db.select(
    'SELECT 1 FROM impact_reviews WHERE work=? AND number=? AND decision IS NULL LIMIT 1',
    [w, n],
  ).isNotEmpty;
  bool _pendingImpact(String w, int n) => _db.select(
    'SELECT 1 FROM impact_base WHERE work=? AND number=?',
    [w, n],
  ).isNotEmpty;

  List<int> itemReviews(String w) => [
    for (final r in _db.select(
      '''SELECT number FROM impact_reviews WHERE work=? AND decision IS NULL
      UNION SELECT number FROM impact_base WHERE work=?''',
      [w, w],
    ))
      r['number'] as int,
  ];

  void guardReview(String w, String chapter) {
    final row = _db.select(
      'SELECT number FROM chapters WHERE work=? AND id=?',
      [w, chapter],
    ).firstOrNull;
    if (row != null && itemReviews(w).contains(row['number'])) {
      throw const LibraryFailure('review_required', '请在影响报告中逐项处理复查原因。');
    }
  }

  void _retainReviews(String w) {
    _db.execute(
      '''UPDATE chapters SET review=1 WHERE work=? AND review=0 AND number IN
      (SELECT number FROM impact_reviews WHERE work=? AND decision IS NULL)''',
      [w, w],
    );
  }

  void _captureBase(String w, int n) {
    _db.execute(
      '''INSERT OR IGNORE INTO impact_base(work,number,node,prior)
      SELECT a.work,a.number,a.node,c.review FROM active_nodes a JOIN chapters c ON a.work=c.work AND a.number=c.number
      WHERE a.work=? AND a.number>=?''',
      [w, n],
    );
  }

  void _captureImpact(
    String w,
    int n,
    String chapter,
    String old,
    String next,
    int rev, {
    String? after,
  }) {
    final active = _active(w, n);
    if (active == null &&
        _db.select('SELECT 1 FROM impact_base WHERE work=? AND number=?', [
          w,
          n,
        ]).isEmpty) {
      return;
    }
    final before = body(w, chapter, old);
    final text = after ?? body(w, chapter, next);
    final delta = TextChange.between(before, text);
    final (left, right) = delta.excerpt(before, radius: 80);
    _captureBase(w, n);
    final baseline =
        _db.select('SELECT node FROM impact_base WHERE work=? AND number=?', [
              w,
              n,
            ]).single['node']
            as String;
    final hit = <String>{};
    final touched = <Json>[];
    for (final p in _proofs(w, active ?? baseline)) {
      final crossed = delta.start < p['end'] && delta.end >= p['start'];
      final affected = crossed || active == null;
      if (affected) hit.addAll([p['proof'], p['fact']]);
      touched.add({
        'label': p['label'],
        'quote': p['text'],
        'status': affected ? '需核对' : '待重验',
      });
    }
    final graph = hit.isEmpty ? null : _ImpactGraph(this, w);
    final paths = graph?.affected(hit) ?? <String>[];
    final hints = <String, String>{};
    if (graph != null) {
      for (final target in paths) {
        if (graph.byAnchor[target] case final Json e) {
          hints[target] = "第 ${e['number']} 章 · ${e['text']}";
        }
      }
      for (final plan in graph.selected.values) {
        hints[_targetPlan(plan.version)] = "第 ${plan.first} 章 · ${plan.title}";
      }
    }
    _db.execute(
      'UPDATE impact_base SET changed=NULL,gap=NULL WHERE work=? AND number>=?',
      [w, n],
    );
    _db.execute(
      "UPDATE impact_edits SET result=? WHERE work=? AND number=? AND result IS NULL",
      [
        jsonEncode({'superseded': true}),
        w,
        n,
      ],
    );
    _db.execute('INSERT INTO impact_edits VALUES(?,?,?,?,NULL)', [
      w,
      rev,
      n,
      jsonEncode({
        'beforeVersion': old,
        'afterVersion': next,
        'before': left,
        'after': right,
        'start': delta.start,
        'end': delta.end,
        'evidence': touched,
        'targets': paths,
        'hints': {for (final target in paths) target: hints[target]},
      }),
    ]);
  }

  void _restoredImpact(String w) {
    // Matching the original chain restores its evidence, not the author's
    // decisions. Leave all outstanding chapter and item flags intact.
    final rows = _db.select(
      '''SELECT b.number,b.node,a.node AS live FROM impact_base b
      LEFT JOIN active_nodes a ON b.work=a.work AND b.number=a.number
      WHERE b.work=? ORDER BY b.number''',
      [w],
    );
    if (rows.every((r) => r['node'] == r['live'])) {
      _db.execute('DELETE FROM impact_base WHERE work=?', [w]);
      _db.execute(
        'UPDATE impact_edits SET result=? WHERE work=? AND result IS NULL',
        [
          jsonEncode({'restored': true}),
          w,
        ],
      );
      return;
    }
    for (final row in rows) {
      if (row['live'] == null) return;
      _compareNode(w, _node(w, row['live']), true);
    }
    _finishImpacts(w, keepReviews: true);
  }
}
