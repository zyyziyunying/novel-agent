part of 'sqlite_library.dart';

const _storySchema = '''
CREATE TABLE IF NOT EXISTS summaries(work TEXT,source TEXT,slot TEXT,inputs TEXT,rule TEXT,content TEXT,PRIMARY KEY(work,source));
CREATE INDEX IF NOT EXISTS summary_slots ON summaries(work,slot);
CREATE TABLE IF NOT EXISTS blurbs(work TEXT PRIMARY KEY,source TEXT,content TEXT);
CREATE TABLE IF NOT EXISTS plans(work TEXT,version TEXT,point TEXT,first INTEGER,last INTEGER,status TEXT,data TEXT,PRIMARY KEY(work,version));
CREATE UNIQUE INDEX IF NOT EXISTS chosen_plan ON plans(work,point) WHERE status='selected';
CREATE TABLE IF NOT EXISTS bindings(work TEXT,chapter TEXT,version TEXT,plan TEXT,PRIMARY KEY(work,chapter,version,plan),FOREIGN KEY(work,plan) REFERENCES plans(work,version));
CREATE TABLE IF NOT EXISTS nodes(work TEXT,id TEXT,number INTEGER,chapter TEXT,version TEXT,parent TEXT,rule TEXT,data TEXT,checkpoint TEXT,PRIMARY KEY(work,id),FOREIGN KEY(work,parent) REFERENCES nodes(work,id),FOREIGN KEY(work,chapter,version) REFERENCES versions(work,chapter,id));
CREATE INDEX IF NOT EXISTS historical_prefix ON nodes(work,chapter,version,parent,rule);
CREATE TABLE IF NOT EXISTS active_nodes(work TEXT,number INTEGER,node TEXT,PRIMARY KEY(work,number),FOREIGN KEY(work,node) REFERENCES nodes(work,id));
CREATE TABLE IF NOT EXISTS published_nodes(work TEXT,node TEXT,PRIMARY KEY(work,node),FOREIGN KEY(work,node) REFERENCES nodes(work,id));
CREATE TABLE IF NOT EXISTS outcome_links(work TEXT,plan TEXT,outcome INTEGER,node TEXT,event INTEGER,reason TEXT,PRIMARY KEY(work,plan,outcome,node,event),FOREIGN KEY(work,node) REFERENCES nodes(work,id),FOREIGN KEY(work,plan) REFERENCES plans(work,version));
CREATE TABLE IF NOT EXISTS plan_reviews(work TEXT,plan TEXT,node TEXT,PRIMARY KEY(work,plan,node),FOREIGN KEY(work,node) REFERENCES nodes(work,id),FOREIGN KEY(work,plan) REFERENCES plans(work,version));
CREATE TABLE IF NOT EXISTS memory_runs(request TEXT PRIMARY KEY,work TEXT,fingerprint TEXT,revision INTEGER,start INTEGER,status TEXT);
''';

extension StoryPlans on SqliteLibrary {
  void _installStory(
    Directory? backup,
    void Function(Directory, Database)? beforeCommit,
  ) {
    _transaction(() {
      _db.execute(_storySchema);
      _db.execute(_taskSchema);
      _installImpact();
      _upgradeInventory();
      _installWorkflows();
      _installModels(backup != null);
      // Pre-node snapshots remain available through the legacy history API.
      _db.execute(
        'UPDATE works SET memory=NULL WHERE memory IS NOT NULL AND NOT EXISTS (SELECT 1 FROM published_nodes p WHERE p.work=works.id AND p.node=works.memory)',
      );
      _db.execute(
        "UPDATE memory_runs SET status='interrupted' WHERE status='running'",
      );
      if (backup != null) {
        beforeCommit?.call(backup, _db);
        _integrity(_db);
      }
    });
  }

  String _target(LibraryCommand c) {
    if (revision != c.expectedRevision) {
      throw const LibraryFailure('version_conflict', '版本已变化，请刷新后重试。');
    }
    final work = c.target.workId!;
    if (_db.select('SELECT 1 FROM works WHERE id=?', [work]).isEmpty) {
      throw const LibraryFailure('target_missing', '目标作品不存在。');
    }
    return work;
  }

  void _finish(LibraryCommand c) {
    _advance(c.expectedRevision);
    _receipt(
      c.requestId,
      BoundReceipt(
        fingerprint: c.fingerprint,
        revision: revision,
        target: c.target,
      ),
    );
  }

  ChapterPlan _plan(String work, String version) {
    final row = _db.select(
      'SELECT data FROM plans WHERE work=? AND version=?',
      [work, version],
    ).firstOrNull;
    if (row == null) {
      throw const LibraryFailure('plan_missing', '本作品中找不到指定规划版本。');
    }
    return ChapterPlan.fromJson(_json(row['data']));
  }

  Iterable<ChapterPlan> _volumes(String work) => _db
      .select(
        "SELECT data FROM plans WHERE work=? AND status='selected' AND json_extract(data,'\$.level')='volume' ORDER BY first",
        [work],
      )
      .map((r) => ChapterPlan.fromJson(_json(r['data'])));

  List<Json> chosen(String work, int number) => [
    for (final row in _db.select(
      "SELECT data FROM plans WHERE work=? AND first<=? AND last>=? AND status='selected' AND coalesce(json_extract(data,'\$.level'),'chapter') IN ('chapter','scene') ORDER BY coalesce(json_extract(data,'\$.order'),0),version",
      [work, number, number],
    ))
      _json(row['data']),
  ];

  void _bindPlans(String work, String chapter, String version, int number) {
    _db.execute(
      "INSERT INTO bindings SELECT work,?,?,version FROM plans WHERE work=? AND first<=? AND last>=? AND status='selected'",
      [chapter, version, work, number, number],
    );
  }

  void saveStory(LibraryCommand c) => _transaction(() {
    final w = _target(c);
    final j = c.payload;
    if (c.operation == 'saveBlurb') {
      _saveBlurb(w, j);
      _finish(c);
      return;
    }
    final version = j['version'] as String;
    if (c.operation == 'savePlan') {
      final p = ChapterPlan.fromJson(j);
      if (_db.select('SELECT 1 FROM plans WHERE work=? AND version=?', [
        w,
        version,
      ]).isNotEmpty) {
        throw const LibraryFailure('version_conflict', '规划版本编号已使用。');
      }
      final prior = _db.select(
        'SELECT data FROM plans WHERE work=? AND point=? LIMIT 1',
        [w, p.point],
      ).firstOrNull;
      if (prior != null &&
          ChapterPlan.fromJson(_json(prior['data'])).level != p.level) {
        throw const FormatException('同一关键点不能更换层级');
      }
      if (p.parent case final parent?) {
        final upper = _plan(w, parent);
        if (!upper.accepts(p) || p.point == upper.point) {
          throw const FormatException('上级规划层级或章节范围不匹配');
        }
      }
      for (final dep in p.dependencies) {
        final earlier = _plan(w, dep);
        if (earlier.first > p.first || earlier.point == p.point) {
          throw const FormatException('规划前置来源必须是其他已存在的前序关键点');
        }
      }
      _db.execute("INSERT INTO plans VALUES(?,?,?,?,?,'candidate',?)", [
        w,
        p.version,
        p.point,
        p.first,
        p.last,
        jsonEncode(p.toJson()),
      ]);
      _inheritConditions(w, p);
    } else {
      final p = _plan(w, version);
      switch (c.operation) {
        case 'choosePlan':
          if (p.level == 'volume') {
            for (final v in _volumes(w)) {
              if (v.point != p.point &&
                  v.last >= p.first &&
                  v.first <= p.last &&
                  (v.first != p.first || v.last != p.last)) {
                throw const FormatException('分卷范围不能交叉，同卷目标请使用相同起止章号');
              }
            }
          }
          _db.execute(
            "UPDATE plans SET status='replaced' WHERE work=? AND point=? AND status='selected'",
            [w, p.point],
          );
          _db.execute(
            "UPDATE plans SET status='selected' WHERE work=? AND version=?",
            [w, version],
          );
        case 'archivePlan':
          _db.execute(
            "UPDATE plans SET status='archived' WHERE work=? AND version=?",
            [w, version],
          );
        case 'reviewPlan':
          if (_active(w, p.last) != j['node']) {
            throw const LibraryFailure('version_conflict', '请在规划末章完成记忆后再核对。');
          }
          _db.execute('INSERT OR IGNORE INTO plan_reviews VALUES(?,?,?)', [
            w,
            p.version,
            j['node'],
          ]);
        case 'linkOutcome':
          final node = _node(w, j['node']);
          final index = j['event'] as int;
          final outcome = j['outcome'] as int;
          if (!p.covers(node.number) ||
              outcome >= p.outcomes.length ||
              index >= node.events.length ||
              _active(w, node.number) != node.basis.id) {
            throw const LibraryFailure('version_conflict', '核对目标或事件已失效。');
          }
          _db.execute(
            'DELETE FROM plan_reviews WHERE work=? AND plan=? AND node=?',
            [w, version, _active(w, p.last)],
          );
          final keys = [w, version, outcome, node.basis.id, index];
          if (j['linked']) {
            _db.execute(
              "INSERT OR REPLACE INTO outcome_links VALUES(?,?,?,?,?,'author')",
              keys,
            );
          } else {
            _db.execute(
              'DELETE FROM outcome_links WHERE work=? AND plan=? AND outcome=? AND node=? AND event=?',
              keys,
            );
          }
        default:
          throw const FormatException('不支持的规划操作');
      }
    }
    _finish(c);
  });

  /// Exact event labels or verbatim evidence are safe suggestions for the
  /// fixture. Other wording is explicitly available for author reconciliation.
  void _match(String w, ChapterNode node) {
    final b = node.basis;
    for (final row in _db.select(
      'SELECT plan FROM bindings WHERE work=? AND chapter=? AND version=?',
      [w, b.chapterId, b.versionId],
    )) {
      final p = _plan(w, row['plan']);
      for (final (i, result) in p.outcomes.indexed) {
        for (final (k, event) in node.events.indexed) {
          if (event.operation == 'set' &&
              event.observer == null &&
              (result == event.value || result == event.evidence.text)) {
            _db.execute("INSERT INTO outcome_links VALUES(?,?,?,?,?,'exact')", [
              w,
              p.version,
              i,
              b.id,
              k,
            ]);
          }
        }
      }
    }
  }
}

// Parent versions are pinned. A new selection can route the author back to
// the same point, but must never silently re-parent an earlier edition.
void _progressTree(List<Json> rows) {
  final byVersion = {for (final r in rows) r['plan']['version']: r};
  final selected = {
    for (final r in rows)
      if (r['status'] == 'selected') r['plan']['point']: r,
  };
  final children = <String, List<Json>>{};
  for (final r in rows) {
    final p = r['plan'];
    final upper = byVersion[p['parent']];
    if (upper == null) continue;
    final current = selected[upper['plan']['point']];
    r['parentChanged'] = current != upper;
    if (current != null) r['currentParent'] = current['plan']['version'];
    if (r['status'] == 'selected') {
      (children[(current ?? upper)['plan']['version']] ??= []).add(r);
    }
  }
  Set<(String, int)> rollup(Json r) {
    final p = r['plan'];
    final events = <(String, int)>{
      for (final l in r['links']) (l['node'], l['event']),
    };
    final sub = children[p['version']] ?? [];
    sub.sort((a, b) {
      final x = a['plan'], y = b['plan'];
      final n = (x['first'] as int).compareTo(y['first']);
      return n != 0 ? n : ((x['order'] ?? 0) as int).compareTo(y['order'] ?? 0);
    });
    r['children'] = [for (final c in sub) c['plan']['version']];
    // A child's completion is never enough to infer the parent's outcome.
    // Only explicit links to that goal count towards its required results.
    final done = {for (final l in r['links']) l['outcome']};
    r['missing'] = [
      for (final (i, v) in (p['outcomes'] as List).indexed)
        if (!done.contains(i)) v,
    ];
    for (final c in sub) {
      final nested = rollup(c);
      if (c['parentChanged'] != true) events.addAll(nested);
    }
    r['eventCount'] = events.length;
    return events;
  }

  for (final r in rows) {
    if (r['plan']['parent'] == null || r['status'] != 'selected') rollup(r);
  }
}
