part of 'sqlite_library.dart';

const _rule = 'chapter-events-v1';

extension ChapterMemory on SqliteLibrary {
  // Upgrade only derived data. The old three-field slot collapsed distinct
  // possessions. Replaying checkpoints in order keeps every historical chain
  // on its own parent, including branches made by restoring older revisions.
  void _upgradeInventory() {
    if (_db
        .select(
          "SELECT 1 FROM sqlite_master WHERE type='table' AND name='inventory_projection'",
        )
        .isNotEmpty) {
      return;
    }
    _db.execute(
      'CREATE TABLE inventory_projection(work TEXT PRIMARY KEY,first INTEGER)',
    );
    final affected = <String, int>{};
    for (final row in _db.select(
      "SELECT work,id FROM nodes WHERE instr(data,'持有物')>0 ORDER BY number",
    )) {
      final w = row['work'] as String;
      final node = _node(w, row['id']);
      for (final (i, event) in node.events.indexed) {
        if (event.property != '持有物') continue;
        affected.putIfAbsent(w, () => node.number);
        _db.execute(
          r'''UPDATE impact_proofs SET data=json_set(data,'$.slot',?)
          WHERE work=? AND node=? AND idx=? AND fact=?''',
          [event.key, w, node.basis.id, i, factId(w, event)],
        );
      }
    }
    for (final entry in affected.entries) {
      final w = entry.key;
      _db.execute('INSERT INTO inventory_projection VALUES(?,?)', [
        w,
        entry.value,
      ]);
      for (final row in _db.select(
        'SELECT id,parent FROM nodes WHERE work=? AND number>=? AND number%10=0 ORDER BY number',
        [w, entry.value],
      )) {
        final state = _state(w, row['parent']);
        _node(w, row['id']).apply(state);
        _db.execute('UPDATE nodes SET checkpoint=? WHERE work=? AND id=?', [
          jsonEncode(state),
          w,
          row['id'],
        ]);
      }
    }
  }

  String? _active(String work, int number) =>
      _db.select('SELECT node FROM active_nodes WHERE work=? AND number=?', [
            work,
            number,
          ]).firstOrNull?['node']
          as String?;

  int covered(String work) =>
      _db.select(
            'SELECT coalesce(max(number),0) AS n FROM active_nodes WHERE work=?',
            [work],
          ).single['n']
          as int;

  ChapterNode _node(String w, String id) {
    final row = _db.select('SELECT * FROM nodes WHERE work=? AND id=?', [
      w,
      id,
    ]).firstOrNull;
    if (row == null) throw const FormatException('记忆节点不存在');
    final n = ChapterNode.fromJson(_json(row['data']));
    final b = n.basis;
    if (b.id != id ||
        b.workId != w ||
        n.number != row['number'] ||
        b.chapterId != row['chapter'] ||
        b.versionId != row['version'] ||
        b.previousId != row['parent'] ||
        b.ruleVersion != row['rule']) {
      throw const FormatException('节点身份与存储来源不符');
    }
    return n;
  }

  /// Replay just the suffix after the nearest checkpoint. Never merge another
  /// chain's state, even if two chapters share the same text object.
  Json _state(String work, String? id, {bool fromStart = false}) {
    final suffix = <ChapterNode>[];
    Json state = {};
    int? next;
    while (id != null) {
      final node = _node(work, id);
      if (next != null && node.number + 1 != next) {
        throw const FormatException('记忆节点顺序不连续');
      }
      if (!fromStart && node.number % 10 == 0) {
        final data = _db.select(
          'SELECT checkpoint FROM nodes WHERE work=? AND id=?',
          [work, id],
        ).single['checkpoint'];
        if (data == null) throw const FormatException('记忆检查点缺失');
        state = _json(data);
        break;
      }
      suffix.add(node);
      next = node.number;
      id = node.basis.previousId;
      if (id == null && node.number != 1) {
        throw const FormatException('记忆缺少前序节点');
      }
    }
    for (final node in suffix.reversed) {
      node.apply(state);
    }
    return state;
  }

  Json stateAt(String work, int number, {bool fromStart = false}) {
    final id = _active(work, number);
    if (id == null) throw const LibraryFailure('memory_stale', '该章记忆尚未补建。');
    return _state(work, id, fromStart: fromStart);
  }

  // Compatibility projection for the existing writing engine and v2 clients.
  // Persist only the terminal node ID, never a fresh copy of all ancestors.
  MemorySnapshot _snapshot(String w, String id) {
    final heads = <String, String>{};
    for (final row in _db.select(
      '''
      WITH RECURSIVE chain(number,chapter,version,parent) AS (
        SELECT number,chapter,version,parent FROM nodes WHERE work=? AND id=?
        UNION ALL
        SELECT n.number,n.chapter,n.version,n.parent FROM nodes n JOIN chain c
        ON n.id=c.parent AND n.work=? AND n.number=c.number-1
      ) SELECT * FROM chain ORDER BY number''',
      [w, id, w],
    )) {
      if (row['number'] != heads.length + 1) {
        throw const FormatException('记忆链不完整');
      }
      heads[row['chapter']] = row['version'];
    }
    final state = _state(w, id);
    return MemorySnapshot(
      id: id,
      sourceHeads: heads,
      facts: [
        for (final v in state.values)
          StoryFact(
            text:
                '${v["observer"] == null ? "" : "${v["observer"]}认知 · "}${v["subject"]} · ${v["property"]}：${v["value"]}',
            chapterId: v['chapterId'],
            versionId: v['versionId'],
            evidence: v['evidence']['text'],
          ),
      ],
    );
  }

  void _checkNode(String w, ChapterNode node, String body) {
    final b = node.basis;
    if (body.trim().isEmpty ||
        w != b.workId ||
        b.ruleVersion != _rule ||
        node.number != covered(w) + 1 ||
        b.previousId != _active(w, node.number - 1) ||
        _db.select(
          'SELECT 1 FROM chapters WHERE work=? AND number=? AND id=? AND head=?',
          [w, node.number, b.chapterId, b.versionId],
        ).isEmpty) {
      throw const LibraryFailure('version_conflict', '正文或前序节点已变化。');
    }
    for (final dep in b.dependencies) {
      if (_db.select(
        'SELECT 1 FROM active_nodes WHERE work=? AND node=? AND number<?',
        [w, dep, node.number],
      ).isEmpty) {
        throw const FormatException('事件引用了前序之外的记忆。');
      }
    }
    for (final evidence in b.evidence) {
      evidence.verify(body);
    }
  }

  void _publishMemory(String w, String id) {
    _db.execute('INSERT OR IGNORE INTO published_nodes VALUES(?,?)', [w, id]);
    _db.execute('UPDATE works SET memory=? WHERE id=?', [id, w]);
    _db.execute(
      "UPDATE tasks SET status='completed' WHERE work=? AND status='pending'",
      [w],
    );
  }

  void _invalidate(String w, int first) {
    _db.execute('DELETE FROM active_nodes WHERE work=? AND number>=?', [
      w,
      first,
    ]);
    _db.execute('UPDATE works SET memory=NULL WHERE id=?', [w]);
  }

  void _restorePrefix(String w) {
    var n = covered(w);
    String? parent = _active(w, n);
    for (final c in _db.select(
      'SELECT * FROM chapters WHERE work=? AND number>? ORDER BY number',
      [w, n],
    )) {
      final found = _db.select(
        'SELECT id FROM nodes WHERE work=? AND chapter=? AND version=? AND parent IS ? AND rule=? ORDER BY rowid DESC LIMIT 1',
        [w, c['id'], c['head'], parent, _rule],
      ).firstOrNull;
      if (found == null) return;
      final node = _node(w, found['id']);
      _checkNode(w, node, body(w, c['id'], c['head']));
      parent = node.basis.id;
      _db.execute('INSERT INTO active_nodes VALUES(?,?,?)', [w, ++n, parent]);
    }
    if (parent != null) _publishMemory(w, parent);
  }

  void checkRunId(LibraryCommand c) {
    final run = _db.select(
      'SELECT fingerprint FROM memory_runs WHERE request=?',
      [c.requestId],
    ).firstOrNull;
    if (run != null && run['fingerprint'] != c.fingerprint) {
      throw const LibraryFailure('request_conflict', '请求编号已用于另一项记忆任务。');
    }
  }

  void _beginRun(LibraryCommand c) {
    final w = _target(c);
    checkRunId(c);
    final id = c.requestId;
    final old = _db.select('SELECT * FROM memory_runs WHERE request=?', [
      id,
    ]).firstOrNull;
    final force = c.operation == 'reextractMemory';
    final first = force ? c.payload['number'] as int : covered(w) + 1;
    if (force &&
        _db.select('SELECT 1 FROM chapters WHERE work=? AND number=?', [
          w,
          first,
        ]).isEmpty) {
      throw const FormatException('指定章节不存在');
    }
    if (old == null && force) {
      _captureBase(w, first);
      _invalidate(w, first);
    }
    _db.execute(
      "INSERT INTO memory_runs VALUES(?,?,?,?,?,'running') ON CONFLICT(request) DO UPDATE SET status='running'",
      [id, w, c.fingerprint, revision, first],
    );
  }

  void _commitNode(
    LibraryCommand c,
    ChapterNode node,
    Json state,
    bool reused,
  ) {
    final work = _target(c);
    final b = node.basis;
    _checkNode(work, node, body(work, b.chapterId, b.versionId));
    node.apply(state);
    _db.execute('INSERT INTO nodes VALUES(?,?,?,?,?,?,?,?,?)', [
      work,
      b.id,
      node.number,
      b.chapterId,
      b.versionId,
      b.previousId,
      b.ruleVersion,
      jsonEncode(node.toJson()),
      node.number % 10 == 0 ? jsonEncode(state) : null,
    ]);
    _db.execute('INSERT INTO active_nodes VALUES(?,?,?)', [
      work,
      node.number,
      b.id,
    ]);
    _match(work, node);
    _indexedNode(work, node, reused);
    final origin = reused
        ? (_db.select(
                'SELECT node FROM impact_base WHERE work=? AND number=?',
                [work, node.number],
              ).firstOrNull?['node']
              as String?)
        : null;
    _product(work, 'memory', b.id, ModelRole.memory, origin: origin);
    _recordChapter(c, node);
  }

  Future<Json> rebuild(
    LibraryCommand c,
    NovelModel model, {
    required Future<void> Function(void Function()) serialize,
  }) async {
    final w = c.target.workId!;
    await serialize(() => _transaction(() => _beginRun(c)));
    try {
      final n = covered(w);
      final chapters = _db.select(
        'SELECT id,number,title,head FROM chapters WHERE work=? AND number>? ORDER BY number',
        [w, n],
      );
      String? parent = _active(w, n);
      final state = _state(w, parent);
      for (final ch in chapters) {
        _target(c);
        final number = ch['number'] as int;
        final text = body(w, ch['id'], ch['head']);
        if (text.trim().isEmpty) {
          throw const LibraryFailure('chapter_empty', '请先保存空白章节，再继续补建。');
        }
        Json? usage;
        final input = ChapterInput(
          onUsage: (v) => usage = v,
          workId: w,
          chapterId: ch['id'],
          versionId: ch['head'],
          title: ch['title'],
          number: number,
          body: text,
          previousId: parent,
          state: state,
        );
        final reused = c.operation == 'reextractMemory'
            ? null
            : _reuse(w, number, ch['head'], text);
        _recordExtraction(c, input, reused != null);
        if (reused == null &&
            input.units > model.inputLimitFor(ModelRole.memory)) {
          throw FormatException(
            '本章与前序状态超出 ${model.inputLimitFor(ModelRole.memory)} 单元预算，请缩小范围。',
          );
        }
        final events =
            reused ??
            await _flowCall<List<Occurrence>>(
              c.requestId,
              'memory',
              'chapter-$number',
              input.units,
              () => extractChanges(model, input),
              input: input.toJson(),
              usage: () => usage,
            );
        final id =
            'node-${_digest(jsonEncode([w, c.requestId, number, parent, ch['head'], _rule]))}';
        final node = ChapterNode(
          number: number,
          basis: MemoryNodeBasis(
            id: id,
            workId: w,
            chapterId: ch['id'],
            versionId: ch['head'],
            ruleVersion: _rule,
            previousId: parent,
            dependencies: events.expand((e) => e.dependencies).toSet().toList(),
            evidence: events.map((e) => e.evidence).toList(),
          ),
          events: events,
        );
        await serialize(
          () => _transaction(() => _commitNode(c, node, state, reused != null)),
        );
        parent = id;
      }
      await serialize(
        () => _transaction(() {
          _target(c);
          _finishImpacts(w);
          if (parent != null) _publishMemory(w, parent);
          _db.execute(
            "UPDATE memory_runs SET status='completed' WHERE request=?",
            [c.requestId],
          );
          _recordMemory(c, parent);
          _finish(c);
        }),
      );
      return {'reused': false};
    } catch (e) {
      _db.execute("UPDATE memory_runs SET status='failed' WHERE request=?", [
        c.requestId,
      ]);
      if (e is LibraryFailure) rethrow;
      if (e is FormatException) {
        throw LibraryFailure(
          'invalid_memory',
          '第 ${covered(w) + 1} 章记忆校验失败，${e.message}',
        );
      }
      if (e is SqliteException) rethrow;
      throw LibraryFailure(
        'model_failed',
        '第 ${covered(w) + 1} 章提取失败，已保留前序节点。',
      );
    }
  }

  Json story(String w, int number, {String? historical}) {
    if (number < 1 ||
        _db.select('SELECT 1 FROM works WHERE id=?', [w]).isEmpty) {
      throw const FormatException('作品或章节位置无效');
    }
    final active = _active(w, number);
    final id = historical ?? active;
    final node = id == null ? null : _node(w, id);
    if (node != null && node.number != number) {
      throw const FormatException('记忆与所选章节不匹配');
    }
    final count = covered(w);
    final run = _db.select(
      'SELECT status FROM memory_runs WHERE work=? ORDER BY rowid DESC LIMIT 1',
      [w],
    ).firstOrNull;
    // Historical checks follow that exact predecessor chain, not today's heads.
    final chain = <int, String>{};
    if (historical != null) {
      var cursor = node;
      while (cursor != null) {
        chain[cursor.number] = cursor.basis.id;
        final prev = cursor.basis.previousId;
        cursor = prev == null ? null : _node(w, prev);
        if (cursor != null && chain.containsKey(cursor.number)) {
          throw const FormatException('记忆链出现循环');
        }
      }
    }
    String? at(int n) => historical != null ? chain[n] : _active(w, n);
    final plans = <Json>[];
    for (final row in _db.select(
      'SELECT * FROM plans WHERE work=? ORDER BY rowid DESC',
      [w],
    )) {
      final p = ChapterPlan.fromJson(_json(row['data']));
      final links = [
        for (final r in _db.select(
          '''SELECT l.*,n.number FROM outcome_links l JOIN nodes n ON n.work=l.work AND n.id=l.node
          WHERE l.work=? AND l.plan=? AND n.number<=? ORDER BY n.number,l.event''',
          [w, p.version, number],
        ))
          if (at(r['number']) == r['node'])
            {
              'outcome': r['outcome'],
              'node': r['node'],
              'event': r['event'],
              'number': r['number'],
              'reason': r['reason'],
            },
      ];
      final fulfilled = links.map((l) => l['outcome']).toSet().length;
      final reviewed =
          number >= p.last &&
          _db.select(
            'SELECT 1 FROM plan_reviews WHERE work=? AND plan=? AND node=?',
            [w, p.version, at(p.last)],
          ).isNotEmpty;
      plans.add({
        'plan': p.toJson(),
        'status': row['status'],
        'links': links,
        'reviewed': reviewed,
        'progress': fulfilled == p.outcomes.length
            ? 'complete'
            : fulfilled > 0
            ? 'partial'
            : reviewed
            ? 'unmet'
            : 'pending',
      });
    }
    _progressTree(plans);
    return {
      'work': w,
      'number': number,
      'covered': count,
      'status': run?['status'],
      'plans': plans,
      'node': node?.toJson(),
      'current': id != null && id == active,
      'state': id == null ? [] : _state(w, id).values.toList(),
      'history': [
        for (final r in _db.select(
          'SELECT id,version FROM nodes WHERE work=? AND number=? ORDER BY rowid DESC',
          [w, number],
        ))
          {'node': r['id'], 'version': r['version']},
      ],
      'bound': _boundPlans(node),
    };
  }

  List<String> _boundPlans(ChapterNode? n) => n == null
      ? []
      : [
          for (final r in _db.select(
            'SELECT plan FROM bindings WHERE work=? AND chapter=? AND version=?',
            [n.basis.workId, n.basis.chapterId, n.basis.versionId],
          ))
            r['plan'] as String,
        ];
}
