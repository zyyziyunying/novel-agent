part of 'sqlite_library.dart';

const _identityConflict = LibraryFailure(
  'request_conflict',
  '同一编号不能替换原请求或临时配置。',
);
const _bindingUnavailable = LibraryFailure(
  'model_unavailable',
  '无法确认原模型、参数或模板可用，请新建任务。',
);
const _template = 'novel-v030-json-1';
final _sessionKey = Object(), _callKey = Object();

String _requestDigest(Object value) => _digest(jsonEncode(sortedJson(value)));
String _bindingId(String scope, String id) => _digest(jsonEncode([scope, id]));

class _Session {
  _Session(this.owner, this.id, this.preview, this.model);
  final SqliteLibrary owner;
  final String id;
  final SettingsPreview preview;
  final NovelModel model;
  T run<T>(T Function() body) =>
      runZoned(body, zoneValues: {_sessionKey: this});
}

class _Call {
  _Call(this.session, this.seq, this.role);
  final _Session session;
  final int seq;
  final ModelRole role;
  Json? usage;
}

extension ModelBindings on SqliteLibrary {
  _Session? get _session {
    final session = Zone.current[_sessionKey] as _Session?;
    return session?.owner == this ? session : null;
  }

  NovelModel? get scopedModel => _session?.model;
  String? get bindingId => _session?.id;

  String? actionBinding(String request) {
    final id = _bindingId('command', request);
    return _binding(id) == null ? null : id;
  }

  Json? _binding(String id) =>
      _db.select('SELECT * FROM model_bindings WHERE id=?', [id]).firstOrNull;

  // Resolve once, under the same writer transaction as task creation.
  _Session _bind({
    required String id,
    required String? work,
    required String kind,
    required Json request,
    required NovelModel model,
    GenerationSettings? settings,
    List<String>? reviews,
    String? legacyProvider,
    String? previous,
  }) {
    final signature = _requestDigest(request);
    final existing = _binding(id);
    late final SettingsPreview preview;
    if (existing != null) {
      if (existing['signature'] != signature ||
          existing['work'] != work ||
          existing['kind'] != kind) {
        throw _identityConflict;
      }
      if (existing['template'] != _template ||
          (existing['provider'] != model.name &&
              !(model is DeepSeekNovelModel &&
                  (existing['provider'] as String).startsWith('deepseek/')))) {
        throw _bindingUnavailable;
      }
      preview = SettingsPreview.fromJson(_readFlow(existing['preview']));
    } else {
      _requireWork(work);
      // The workflow caller already verified the parent belongs to this work.
      // A pre-v4 task can be referenced by request.previousTask without inventing a binding.
      final query = SettingsPreviewRequest.fromJson({
        'kind': kind,
        'work': ?work,
        if (reviews != null && reviews.isNotEmpty) 'reviews': reviews,
        'temporary': ?settings?.data['temporary'],
      });
      if (legacyProvider != null) {
        if (legacyProvider != model.name ||
            settings != null ||
            !(model is DeepSeekNovelModel ||
                legacyProvider == 'fixture/local')) {
          throw _bindingUnavailable;
        }
        preview = deepSeekSettings(
          serviceModel: model is DeepSeekNovelModel
              ? model.modelName
              : serviceAlias,
        ).preview(query);
      } else {
        preview = previewSettings(query, model);
        if (settings != null &&
            (settings.data['configRevision'] !=
                    preview.data['configRevision'] ||
                settings.data['version'] != preview.data['version'] ||
                settings.data['previewDigest'] != preview.previewDigest)) {
          throw const LibraryFailure('preview_conflict', '配置或任务范围已改变，请刷新预览。');
        }
      }
      if (!preview.valid) throw SettingsValidationFailure(preview);
      _db.execute(
        'INSERT INTO model_bindings VALUES(?,?,?,?,?,?,?,?,?,?,NULL)',
        [
          id,
          work,
          kind,
          signature,
          _storeFlow(request),
          _storeFlow(preview.data),
          model.name,
          _template,
          DateTime.now().millisecondsSinceEpoch,
          previous != null && _binding(previous) != null ? previous : null,
        ],
      );
    }
    NovelModel scoped = model;
    if (model is DeepSeekNovelModel) {
      try {
        scoped = DeepSeekNovelModel.bound(
          model,
          preview,
          (role, messages) {
            final call = Zone.current[_callKey] as _Call?;
            if (call == null || call.session.id != id || call.role != role) {
              throw _identityConflict;
            }
            _transaction(() {
              final ref = _storeFlow(messages);
              final prior = _db.select(
                'SELECT a.wire FROM model_attempts a JOIN model_attempts b USING(binding,role,target) WHERE b.binding=? AND b.seq=? AND a.wire IS NOT NULL LIMIT 1',
                [id, call.seq],
              ).firstOrNull;
              if (prior != null && prior['wire'] != ref) throw _sourceChanged;
              _db.execute(
                'UPDATE model_attempts SET wire=? WHERE binding=? AND seq=?',
                [ref, id, call.seq],
              );
            });
          },
          (usage) {
            final call = Zone.current[_callKey] as _Call?;
            if (call?.session.id == id) call!.usage = usage;
            model.onAttempt?.call(usage);
          },
        );
      } on FormatException {
        throw _bindingUnavailable;
      }
    }
    return _Session(this, id, preview, scoped);
  }

  Future<Json> bindCommand(
    LibraryCommand c,
    NovelModel? model,
    Future<Json> Function() invoke,
  ) {
    final kind = switch (c.operation) {
      'proposeChapter' => 'write',
      'proposeEdit' => 'edit',
      'sendDiscussionMessage' => 'discussion',
      'rebuildMemory' || 'reextractMemory' => 'memory',
      _ => null,
    };
    if (_session != null) return invoke();
    final id = _bindingId('command', c.requestId);
    final saved = _binding(id);
    if (saved != null && saved['signature'] != _requestDigest(c.toV3())) {
      throw _identityConflict;
    }
    if (_db.select('SELECT 1 FROM creative_runs WHERE child=?', [
      c.requestId,
    ]).isNotEmpty) {
      throw _identityConflict;
    }
    if (kind == null) return invoke();
    final prior = receipt(c.requestId);
    if (prior != null && prior.fingerprint != c.fingerprint) {
      throw _identityConflict;
    }
    if (prior != null && kind == 'discussion') {
      final row = _db.select(
        'SELECT data FROM discussions WHERE work=? AND id=?',
        [c.target.workId, c.target.discussionId],
      ).firstOrNull;
      if (row != null &&
          Discussion.fromJson(_json(row['data'])).turns.any(
            (t) => t.requestId == c.requestId && t.status == 'completed',
          )) {
        return invoke();
      }
    }
    if (model == null) {
      if (saved != null || c.modelSettings != null) throw _bindingUnavailable;
      return invoke();
    }
    String? legacy;
    if (saved == null) {
      final input = _stored(c.target.workId!, c.requestId);
      if (input != null) {
        legacy = input.data['provider'];
      } else if (prior != null && kind == 'discussion') {
        final row = _db.select(
          'SELECT data FROM discussions WHERE work=? AND id=?',
          [c.target.workId, c.target.discussionId],
        ).firstOrNull;
        if (row == null ||
            !Discussion.fromJson(_json(row['data'])).turns.any(
              (t) =>
                  t.requestId == c.requestId &&
                  t.errorCode == 'model_unavailable',
            )) {
          throw _bindingUnavailable;
        }
      } else if (_db.select('SELECT 1 FROM memory_runs WHERE request=?', [
        c.requestId,
      ]).isNotEmpty) {
        throw _bindingUnavailable;
      }
      if (prior == null && c.expectedRevision != revision) throw _sourceChanged;
    }
    final session = _transaction(
      () => _bind(
        id: id,
        work: c.target.workId,
        kind: kind,
        request: c.toV3(),
        model: model,
        settings: c.modelSettings,
        legacyProvider: legacy,
      ),
    );
    return session.run(invoke);
  }

  // Only page through metadata. Inputs, manuscript and parameter snapshots
  // stay behind the explicitly scoped details endpoint.
  Json modelHistory(String? work, {String? before}) {
    _requireWork(work);
    final cursor = before == null
        ? null
        : _db.select(
            'SELECT rowid FROM model_bindings WHERE id=? AND work IS ?',
            [before, work],
          ).firstOrNull?['rowid'];
    if (before != null && cursor == null) {
      throw const LibraryFailure('target_missing', '历史游标与作品不匹配。');
    }
    final rows = _db.select(
      '''
      SELECT id,work,kind,created,provider,result IS NOT NULL AS hasResult
      FROM model_bindings WHERE work IS ? AND (? IS NULL OR rowid < ?)
      ORDER BY rowid DESC LIMIT 31
    ''',
      [work, cursor, cursor],
    );
    return {
      'work': work,
      'records': [
        for (final row in rows.take(30))
          {
            ...row,
            'attempts': [
              for (final a in _db.select(
                'SELECT role,status FROM model_attempts WHERE binding=? ORDER BY seq',
                [row['id']],
              ))
                {...a},
            ],
          },
      ],
      'before': rows.length > 30 ? rows[29]['id'] : null,
    };
  }

  // A failed discussion may be retried after a full page reload. Recover
  // the original v3 envelope, including any one-turn preview identity.
  Json modelCommand(String work, String request) {
    _requireWork(work);
    final row = _binding(_bindingId('command', request));
    if (row != null && row['work'] != work) {
      throw const LibraryFailure('target_missing', '该请求不属于当前作品。');
    }
    return {
      'work': work,
      'request': request,
      'command': row == null ? null : _readFlow(row['request']),
    };
  }

  Json bindingDetails(String id, {String? work, bool inputs = false}) {
    final row = _binding(id);
    if (row == null || row['work'] != work) {
      throw const LibraryFailure('target_missing', '找不到该范围的任务绑定');
    }
    final attempts = _db.select(
      'SELECT * FROM model_attempts WHERE binding=? ORDER BY seq',
      [id],
    );
    final result = row['result'] == null ? null : _readFlow(row['result']);
    return {
      for (final k in [
        'id',
        'work',
        'kind',
        'provider',
        'template',
        'created',
        'previous',
      ])
        k: row[k],
      'request': _readFlow(row['request']),
      'preview': _readFlow(row['preview']),
      'rollingAlias': (row['provider'] as String).startsWith('deepseek/'),
      'attempts': [
        for (final a in attempts)
          {
            ...a,
            'usage': a['usage'] == null ? null : _json(a['usage']),
            if (inputs) 'data': _readFlow(a['input']),
            if (inputs && a['wire'] != null) 'messages': _readFlow(a['wire']),
          },
      ],
      'products': [
        for (final p in _db.select(
          'SELECT kind,product,seq,origin FROM model_products WHERE binding=?',
          [id],
        ))
          {...p},
      ],
      'skips': [
        if ({'write', 'edit', 'discussion'}.contains(row['kind']) &&
            attempts.any((a) => a['role'] == row['kind']) &&
            !attempts.any((a) => a['role'] == 'selection'))
          {'role': 'selection', 'reason': 'not_required'},
        if (result?['reused'] == true && row['kind'] == 'summary')
          {'role': 'summary', 'reason': 'reused', 'origin': result['origin']},
        for (final p in _db.select(
          'SELECT product,origin FROM model_products WHERE binding=? AND origin IS NOT NULL',
          [id],
        ))
          {
            'role': 'memory',
            'reason': 'reused',
            'product': p['product'],
            'origin': p['origin'],
          },
      ],
      'result': ?result,
    };
  }

  void _product(
    String work,
    String kind,
    String product,
    ModelRole role, {
    String? origin,
  }) {
    final id = bindingId;
    if (id == null) return;
    final seq = origin == null
        ? _db.select(
            "SELECT max(seq) AS seq FROM model_attempts WHERE binding=? AND role=? AND status='completed'",
            [id, role.name],
          ).single['seq']
        : null;
    _db.execute('INSERT OR IGNORE INTO model_products VALUES(?,?,?,?,?,?)', [
      work,
      kind,
      product,
      id,
      seq,
      origin,
    ]);
  }

  Json? productOrigin(String work, String kind, String product) {
    final row = _db.select(
      'SELECT binding,seq,origin FROM model_products WHERE work=? AND kind=? AND product=?',
      [work, kind, product],
    ).firstOrNull;
    return row == null ? null : {...row};
  }

  Future<T> _attempt<T>(
    String step,
    ModelRole role,
    String target,
    int units,
    Object input,
    Future<T> Function() invoke, {
    Json? Function()? usage,
  }) async {
    final session = _session;
    if (session == null) return invoke();
    final id = session.id;
    final previous = _db.select(
      'SELECT * FROM model_attempts WHERE binding=? AND role=? AND target=? ORDER BY seq DESC LIMIT 1',
      [id, role.name, target],
    ).firstOrNull;
    final ref = _transaction(() => _storeFlow(input));
    if (previous != null && previous['input'] != ref) throw _sourceChanged;
    if (role == ModelRole.selection && previous?['selection'] != null) {
      final keys = List<String>.from(_readFlow(previous!['selection']));
      return KnowledgeSelection(
            keys,
            usage: previous['usage'] == null ? {} : _json(previous['usage']),
          )
          as T;
    }
    final seq =
        (_db.select(
              'SELECT coalesce(max(seq),0)+1 AS n FROM model_attempts WHERE binding=?',
              [id],
            ).single['n']
            as int);
    final call = _Call(session, seq, role);
    _db.execute(
      "INSERT INTO model_attempts VALUES(?,?,?,?,?,?,?,'running',?,?,NULL,NULL,NULL,NULL)",
      [
        id,
        seq,
        step,
        role.name,
        target,
        (previous?['attempt'] ?? 0) + 1,
        DateTime.now().millisecondsSinceEpoch,
        units,
        ref,
      ],
    );
    try {
      final result = await runZoned(invoke, zoneValues: {_callKey: call});
      final used =
          call.usage ??
          switch (result) {
            RoleResult r => r.usage,
            KnowledgeSelection r => r.usage,
            ModelDraft r => r.usage,
            _ => usage?.call(),
          };
      _transaction(() {
        _db.execute(
          "UPDATE model_attempts SET status='completed',usage=?,selection=? WHERE binding=? AND seq=?",
          [
            used == null ? null : jsonEncode(used),
            result is KnowledgeSelection ? _storeFlow(result.keys) : null,
            id,
            seq,
          ],
        );
      });
      return result;
    } on Object catch (e) {
      final used = e is DeepSeekFailure ? e.usage : call.usage;
      _db.execute(
        "UPDATE model_attempts SET status='failed',usage=?,reason=? WHERE binding=? AND seq=?",
        [
          used == null ? null : jsonEncode(used),
          switch (e) {
            LibraryFailure f => f.code,
            DeepSeekFailure f =>
              f.usage['attempt']?['status'] ?? 'provider_failed',
            FormatException() => 'invalid_response',
            TimeoutException() => 'timeout',
            _ => 'generation_failed',
          },
          id,
          seq,
        ],
      );
      rethrow;
    }
  }
}

extension DerivedRequests on SqliteLibrary {
  Json derivedReceipt(String? work, String request) {
    final id = _bindingId('derived', request);
    final row = _binding(id);
    if (row == null || row['work'] != work) {
      throw const LibraryFailure('target_missing', '当前范围尚无此请求的记录。');
    }
    return {
      'work': work,
      'requestId': request,
      'bindingId': id,
      'result': row['result'] == null ? null : _readFlow(row['result']),
    };
  }

  // Legacy derive/advice calls had no request ID. They still use source cache
  // semantics. Supplying an ID also makes a lost response replayable.
  Future<Json> _derivedRequest(
    Json data,
    String? work,
    String kind,
    NovelModel? model,
    Future<Json> Function(NovelModel?) invoke,
  ) async {
    final settings = data.containsKey('modelSettings')
        ? GenerationSettings.fromJson(data['modelSettings'])
        : null;
    final request = data.containsKey('requestId')
        ? readText(data['requestId'])
        : null;
    if (request == null && (settings != null || data['recompute'] == true)) {
      throw const FormatException('请提供请求编号');
    }
    final id = _bindingId(
      'derived',
      request ?? 'auto-${DateTime.now().microsecondsSinceEpoch}-${++_serial}',
    );
    final prior = _binding(id);
    if (prior != null) {
      if (prior['signature'] != _requestDigest(data)) throw _identityConflict;
      if (prior['result'] != null) {
        return {
          ..._readFlow(prior['result']) as Json,
          'bindingId': id,
          'replayed': true,
        };
      }
      final flight = _derived[id];
      if (flight != null) return flight;
    }
    if (model == null) {
      if (settings != null || request != null) throw _bindingUnavailable;
      return invoke(null);
    }
    final session = _transaction(
      () => _bind(
        id: id,
        work: work,
        kind: kind,
        request: data,
        model: model,
        settings: settings,
      ),
    );
    final task = session.run(() async {
      final result = await invoke(session.model);
      if (_binding(id)!['result'] == null) {
        _transaction(() => _completeDerived(id, result));
      }
      return {...result, 'bindingId': id};
    });
    _derived[id] = task;
    try {
      return await task;
    } finally {
      _derived.remove(id);
    }
  }

  void _completeDerived(String id, Json result) {
    _db.execute('UPDATE model_bindings SET result=? WHERE id=?', [
      _storeFlow(result),
      id,
    ]);
  }
}
