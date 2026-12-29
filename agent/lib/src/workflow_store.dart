part of 'sqlite_library.dart';

const _flowSchema = '''
CREATE TABLE IF NOT EXISTS creative_runs(
 work TEXT, id TEXT, kind TEXT, revision INTEGER, provider TEXT, request TEXT, child TEXT UNIQUE,
 proposal TEXT, anchor TEXT, PRIMARY KEY(work,id));
CREATE TABLE IF NOT EXISTS creative_steps(
 work TEXT, task TEXT, role TEXT, status TEXT, attempts INTEGER, input TEXT, output TEXT,
 usage TEXT, message TEXT, PRIMARY KEY(work,task,role));
CREATE TABLE IF NOT EXISTS creative_chapters(
 child TEXT, number INTEGER, attempt INTEGER, version TEXT, parent TEXT, units INTEGER, reused INTEGER, node TEXT,
 PRIMARY KEY(child,number,attempt));
CREATE TABLE IF NOT EXISTS creative_calls(
 child TEXT, role TEXT, purpose TEXT, units INTEGER, status TEXT, usage TEXT);
CREATE INDEX IF NOT EXISTS creative_calls_by_step ON creative_calls(child,role);
CREATE TABLE IF NOT EXISTS task_limits(work TEXT,request TEXT,limits TEXT,PRIMARY KEY(work,request));
''';

String _child(WorkflowRequest q) => impactId('workflow', [q.work, q.id]);

extension CreativeStore on SqliteLibrary {
  void _installWorkflows() {
    _db.execute(_flowSchema);
    _db.execute(
      "UPDATE creative_calls SET status='interrupted' WHERE status='running'",
    );
    _db.execute(
      "UPDATE creative_steps SET status='interrupted',message='服务中断，请核对来源后重试。' WHERE status='running'",
    );
  }

  // Keep attempts separate from business results, including timed-out calls.
  Future<T> _flowCall<T>(
    String child,
    String role,
    String purpose,
    int units,
    Future<T> Function() call, {
    required Object input,
    Json? Function()? usage,
  }) async {
    final actual = purpose == 'selection'
        ? ModelRole.selection
        : ModelRole.parse(role);
    return _attempt(
      role,
      actual,
      purpose,
      units,
      input,
      () => _creativeCall(child, role, purpose, units, call, usage),
      usage: usage,
    );
  }

  Future<T> _creativeCall<T>(
    String child,
    String role,
    String purpose,
    int units,
    Future<T> Function() call,
    Json? Function()? usage,
  ) async {
    if (_db.select('SELECT 1 FROM creative_runs WHERE child=?', [
      child,
    ]).isEmpty) {
      return call();
    }
    _db.execute("INSERT INTO creative_calls VALUES(?,?,?,?,'running',NULL)", [
      child,
      role,
      purpose,
      units,
    ]);
    final key = _db.lastInsertRowId;
    try {
      final result = await call();
      final used = switch (result) {
        RoleResult r => r.usage,
        KnowledgeSelection r => r.usage,
        ModelDraft r => r.usage,
        _ => usage?.call(),
      };
      _db.execute(
        "UPDATE creative_calls SET status='completed',usage=? WHERE rowid=?",
        [used == null || used.isEmpty ? null : jsonEncode(used), key],
      );
      return result;
    } on Object catch (error) {
      _db.execute(
        "UPDATE creative_calls SET status='failed',usage=? WHERE rowid=?",
        [error is DeepSeekFailure ? jsonEncode(error.usage) : null, key],
      );
      rethrow;
    }
  }

  String _storeFlow(Object data) => _put(jsonEncode(_pack(data)));
  dynamic _readFlow(String key) =>
      _unpack(jsonDecode(_get(key, '创作任务')), '创作任务');

  Json? _runRow(String w, String id) {
    final r = _db.select('SELECT * FROM creative_runs WHERE work=? AND id=?', [
      w,
      id,
    ]).firstOrNull;
    return r == null ? null : {...r};
  }

  Json _step(WorkflowRequest q, String role) => {
    ..._db.select(
      'SELECT * FROM creative_steps WHERE work=? AND task=? AND role=?',
      [q.work, q.id, role],
    ).single,
  };

  void _newRun(WorkflowRequest q, NovelModel model) {
    if (q.revision != revision) throw _sourceChanged;
    if (_db.select('SELECT 1 FROM works WHERE id=?', [q.work]).isEmpty) {
      throw const LibraryFailure('target_missing', '作品不存在。');
    }
    if (q.kind == 'review') _reviewSource(q.work, q.options['proposalId']);
    final n = covered(q.work);
    final child = _child(q);
    if (receipt(child) != null || _stored(q.work, child) != null) {
      throw const LibraryFailure('request_conflict', '任务编号已被占用。');
    }
    if (actionBinding(child) != null) throw _identityConflict;
    _db.execute('INSERT INTO creative_runs VALUES(?,?,?,?,?,?,?,?,?)', [
      q.work,
      q.id,
      q.kind,
      q.revision,
      model.name,
      _storeFlow(q.data),
      child,
      q.options['proposalId'],
      _active(q.work, n),
    ]);
    for (final role in q.steps) {
      _db.execute(
        "INSERT INTO creative_steps VALUES(?,?,?,'waiting',0,NULL,NULL,NULL,NULL)",
        [q.work, q.id, role],
      );
    }
  }

  void _startRole(WorkflowRequest q, String role, Json input) {
    _transaction(() {
      final saved = _step(q, role);
      final ref = _storeFlow(input);
      if (saved['input'] != null && saved['input'] != ref) throw _sourceChanged;
      _db.execute(
        """UPDATE creative_steps SET status='running',attempts=attempts+1,input=?,message=NULL
        WHERE work=? AND task=? AND role=?""",
        [ref, q.work, q.id, role],
      );
    });
  }

  void _finishRole(
    String w,
    String task,
    String role,
    Json output, {
    Json? usage,
  }) {
    _db.execute(
      """UPDATE creative_steps SET status='completed',output=?,usage=?,message=NULL
      WHERE work=? AND task=? AND role=?""",
      [
        _storeFlow(output),
        usage == null ? null : jsonEncode(usage),
        w,
        task,
        role,
      ],
    );
  }

  void _roleFailure(WorkflowRequest q, String role, Object error) {
    final stale =
        error is LibraryFailure &&
        {
          'version_conflict',
          'proposal_unavailable',
          'request_conflict',
        }.contains(error.code);
    final msg = switch (error) {
      LibraryFailure e => e.message,
      FormatException e => e.message,
      TimeoutException _ => '本步超时，已保留其他成果。',
      _ => '本步未完成，已保留此前成果。请检查模型或服务后重试。',
    };
    _db.execute(
      """UPDATE creative_steps SET status=?,message=? WHERE work=? AND task=? AND role=? AND status!='completed'""",
      [stale ? 'stale' : 'failed', msg, q.work, q.id, role],
    );
  }

  // Called inside the original proposal transaction. A crash after commit
  // must not leave the writer eligible to generate the same proposal again.
  void _recordDraft(String w, LibraryCommand? command, Proposal p) {
    if (command == null) return;
    _product(
      w,
      'proposal',
      p.id,
      command.operation == 'proposeEdit' ? ModelRole.edit : ModelRole.write,
    );
    final row = _db.select(
      'SELECT id,kind FROM creative_runs WHERE work=? AND child=?',
      [w, command.requestId],
    ).firstOrNull;
    if (row == null) return;
    final id = row['id'];
    _db.execute('UPDATE creative_runs SET proposal=? WHERE work=? AND id=?', [
      p.id,
      w,
      id,
    ]);
    _finishRole(w, id, row['kind'], {
      'proposalId': p.id,
      'chapterId': p.chapterId,
      'snapshot': p.context['taskSnapshotId'],
      'request': command.requestId,
    }, usage: p.usage);
  }

  void _recordExtraction(LibraryCommand c, ChapterInput input, bool reused) {
    if (_db.select('SELECT 1 FROM creative_runs WHERE child=?', [
      c.requestId,
    ]).isEmpty) {
      return;
    }
    _db.execute(
      '''INSERT INTO creative_chapters VALUES(?,?,(SELECT count(*)+1 FROM creative_chapters WHERE child=? AND number=?),?,?,?,?,NULL)''',
      [
        c.requestId,
        input.number,
        c.requestId,
        input.number,
        input.versionId,
        input.previousId,
        reused ? 0 : input.units,
        reused ? 1 : 0,
      ],
    );
  }

  void _recordChapter(LibraryCommand c, ChapterNode node) {
    _db.execute(
      '''UPDATE creative_chapters SET node=? WHERE child=? AND number=? AND attempt=
       (SELECT max(attempt) FROM creative_chapters WHERE child=? AND number=?)''',
      [node.basis.id, c.requestId, node.number, c.requestId, node.number],
    );
  }

  void _recordMemory(LibraryCommand c, String? head) {
    final w = c.target.workId!;
    final id = _db.select(
      'SELECT id FROM creative_runs WHERE work=? AND child=?',
      [w, c.requestId],
    ).firstOrNull?['id'];
    if (id == null) return;
    _finishRole(w, id, 'memory', {'node': head, 'covered': covered(w)});
    _db.execute(
      "UPDATE creative_steps SET attempts=1 WHERE work=? AND task=? AND role='impact'",
      [w, id],
    );
    _finishRole(w, id, 'impact', {
      'node': head,
      'modelCalls': 0,
      'blockers': nextBlockers(w),
      'reviews': [
        for (final r in _db.select(
          'SELECT data FROM impact_reviews WHERE work=? AND decision IS NULL ORDER BY number',
          [w],
        ))
          {
            'number': _json(r['data'])['number'],
            'reason': _json(r['data'])['reason'],
          },
      ],
    });
  }

  Json workflows(String work, {String? task}) {
    if (_db.select('SELECT 1 FROM works WHERE id=?', [work]).isEmpty) {
      throw const LibraryFailure('target_missing', '作品不存在。');
    }
    final rows = _db.select(
      '''SELECT r.*,p.status AS decision FROM creative_runs r
      LEFT JOIN proposals p ON p.work=r.work AND p.id=r.proposal
      WHERE r.work=? AND (? IS NULL OR r.id=?) ORDER BY r.rowid DESC''',
      [work, task, task],
    );
    if (task != null && rows.isEmpty) {
      throw const LibraryFailure('target_missing', '找不到本作品的创作任务。');
    }
    final entries = <Json>[];
    for (final r in rows) {
      final id = r['id'], child = r['child'];
      final steps = <Json>[];
      for (final s in _db.select(
        'SELECT * FROM creative_steps WHERE work=? AND task=? ORDER BY rowid',
        [work, id],
      )) {
        final role = s['role'];
        steps.add({
          'id': impactId('step', [work, id, role]),
          for (final k in ['role', 'status', 'attempts', 'message']) k: s[k],
          if (task != null) ...{
            'calls': [
              for (final call in _db.select(
                'SELECT * FROM creative_calls WHERE child=? AND role=? ORDER BY rowid',
                [child, role],
              ))
                {
                  'purpose': call['purpose'],
                  'units': call['units'],
                  'status': call['status'],
                  'usage': call['usage'] == null ? null : _json(call['usage']),
                },
            ],
            'input': s['input'] == null ? null : _readFlow(s['input']),
            'output': s['output'] == null ? null : _readFlow(s['output']),
            'usage': s['usage'] == null ? null : _json(s['usage']),
            if (['write', 'edit'].contains(role) &&
                _stored(work, child) != null)
              'writing': taskDetails(work, child),
            if (role == 'memory')
              'chapters': [
                for (final row in _db.select(
                  'SELECT * FROM creative_chapters WHERE child=? ORDER BY number,attempt',
                  [child],
                ))
                  {...row},
              ],
          },
        });
      }
      entries.add({
        for (final k in [
          'id',
          'kind',
          'revision',
          'provider',
          'proposal',
          'decision',
        ])
          k: r[k],
        'steps': steps,
        'active': _flowBusy.contains((work, id)),
        if (task != null) ...{
          'binding': _binding(_bindingId('workflow', child)) == null
              ? null
              : bindingDetails(_bindingId('workflow', child), work: work),
          'request': _readFlow(r['request']),
          if (r['proposal'] != null)
            'edit': _json(
              _db.select(
                'SELECT summary FROM proposals WHERE work=? AND id=?',
                [work, r['proposal']],
              ).single['summary'],
            )['baseHeads'].isNotEmpty,
          if (r['proposal'] != null)
            'candidate': proposal(work, r['proposal']).proposal.body,
        },
      });
    }
    final count =
        _db.select('SELECT count(*) AS n FROM chapters WHERE work=?', [
              work,
            ]).single['n']
            as int;
    return {
      'work': work,
      'task': task,
      'nextPlans': [
        for (final p in chosen(work, count + 1))
          {'title': p['title'], 'version': p['version']},
      ],
      'selected': [
        for (final r in _db.select(
          "SELECT version FROM plans WHERE work=? AND status='selected' ORDER BY first",
          [work],
        ))
          r['version'],
      ],
      'revision': revision,
      'runs': entries,
      'covered': covered(work),
      'count': count,
    };
  }
}
