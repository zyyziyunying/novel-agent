part of 'sqlite_library.dart';

extension CreativeWorkflows on SqliteLibrary {
  Future<Json> runWorkflow(
    WorkflowRequest request,
    LibraryService service, {
    bool asyncRequest = false,
  }) async {
    if (!identical(service.repository, this)) throw _sourceChanged;
    await service.initialize();
    final w = request.work, id = request.id, key = (w, id);
    Json report() => workflows(w, task: id);
    final existing = _runRow(w, id);
    final model = service.model;
    var q = request;
    if (existing != null) {
      q = WorkflowRequest.fromJson(_readFlow(existing['request']));
      if (request.kind != 'resume') {
        if (q.canonical != request.canonical) {
          throw const LibraryFailure('request_conflict', '创作任务编号已用于其他输入。');
        }
        // Replaying a POST is a read. Retrying a failed call needs explicit intent.
        return report();
      }
      if (request.revision != revision) throw _sourceChanged;
      if (q.steps.every((s) => _step(q, s)['status'] == 'completed') ||
          _flowBusy.contains(key)) {
        return report();
      }
    } else if (request.kind == 'resume') {
      throw const LibraryFailure('target_missing', '找不到本作品的任务。');
    }
    if (model == null) {
      throw const LibraryFailure('model_unavailable', '请先配置模型。');
    }
    final session = _transaction(() {
      final parent = q.data['previousTask'];
      final prior = parent == null ? null : _runRow(w, parent);
      if (parent != null && prior == null) throw _identityConflict;
      final binding = _bindingId('workflow', _child(q));
      if (existing != null &&
          _binding(binding) == null &&
          existing['provider'] == null) {
        throw _bindingUnavailable;
      }
      final frozen = _bind(
        id: binding,
        work: w,
        kind: q.kind,
        request: q.data,
        model: model,
        reviews: List<String>.from(q.options['reviews'] ?? []),
        legacyProvider: existing?['provider'],
        previous: prior == null ? null : _bindingId('workflow', prior['child']),
        settings: q.data.containsKey('modelSettings')
            ? GenerationSettings.fromJson(q.data['modelSettings'])
            : null,
      );
      if (existing == null) _newRun(q, model);
      return frozen;
    });
    if (!_flowBusy.add(key)) return report();
    Future<void> process() => session.run(() async {
      try {
        Future<void> run(String role) async {
          final step = _step(q, role);
          if (['completed', 'stale'].contains(step['status'])) return;
          try {
            if (reviewRoles.contains(role) || role == 'plan') {
              await _role(q, role, session.model);
            } else {
              final row = _runRow(w, id)!;
              if (revision != q.revision) throw _sourceChanged;
              final isMemory = role == 'memory';
              final previous = _db.select(
                'SELECT node FROM creative_chapters WHERE child=? AND node IS NOT NULL ORDER BY number DESC LIMIT 1',
                [row['child']],
              ).firstOrNull;
              final anchor = previous?['node'] ?? row['anchor'];
              if (anchor != _active(w, covered(w))) throw _sourceChanged;
              final command = LibraryCommand(
                target: CommandTarget.work(w),
                expectedRevision: q.revision,
                requestId: _child(q),
                operation: isMemory
                    ? 'rebuildMemory'
                    : role == 'write'
                    ? 'proposeChapter'
                    : 'proposeEdit',
                payload: {...q.options}..remove('reviews'),
              );
              _startRole(q, role, {
                'command': command.toV3(),
                'anchor': row['anchor'],
              });
              await service.executeChange(command);
              if (_step(q, role)['status'] != 'completed') throw _sourceChanged;
            }
          } on Object catch (e) {
            _roleFailure(q, role, e);
          }
        }

        if (q.kind != 'review') {
          await run(q.kind);
          if (_step(q, q.kind)['status'] != 'completed') return;
        }
        await Future.wait(q.steps.where(reviewRoles.contains).map(run));
      } finally {
        _flowBusy.remove(key);
      }
    });

    if (asyncRequest) {
      // Identity, role snapshot and steps are committed before acknowledging.
      // No work depends on the client keeping the response stream open.
      unawaited(
        Future<void>(() async {
          try {
            await process();
          } on Object {
            // Ordinary step errors are recorded above. A store failure may also
            // prevent recording a transition. Leave it recoverable on restart.
          }
        }),
      );
    } else {
      await process();
    }
    return report();
  }

  // Use the scoped directory path. This verification must not materialize
  // the full manuscript or unrelated document bodies.
  LibraryWorkspace _sources(String w) => forCommand(
    LibraryCommand(
      requestId: 'workflow-sources',
      expectedRevision: revision,
      target: CommandTarget.work(w),
      operation: 'proposeChapter',
      payload: {'instruction': '核对当前来源'},
    ),
    verifyOnly: true,
  );

  Json _planning(WorkflowRequest q) {
    final w = q.work;
    if (q.revision != revision ||
        _runRow(w, q.id)!['anchor'] != _active(w, covered(w))) {
      throw _sourceChanged;
    }
    final base = _sources(w), owner = base.work(w), n = owner.chapters.length;
    final first = q.options['first'] as int, count = q.options['count'] as int;
    if (first <= n) throw const FormatException('请从尚未写出的章节开始推演。');
    if (n != covered(w) ||
        hasBlank(w) ||
        owner.chapters.any((c) => c.needsReview)) {
      throw const LibraryFailure('memory_stale', '请先补齐正文、记忆和未决复查，再以当前结局推演。');
    }
    final warnings = <String>[];
    final catalog = knowledgeCatalog(base, base.captureBasis(w));
    return {
      'work': w,
      ...q.options,
      'until': n,
      'node': _active(w, n),
      'facts': n == 0 ? [] : _visible(w, n, null, []).take(16).toList(),
      'summaries': _synopses(w, n, warnings),
      'warnings': warnings,
      'selectedPlans': [
        for (final r in _db.select(
          "SELECT data FROM plans WHERE work=? AND status='selected' AND first<? AND last>=? ORDER BY first,version",
          [w, first + count, n],
        ))
          _json(r['data']),
      ],
      'catalog': catalog,
      'requiredDocuments': [
        for (final e in catalog)
          if (e['requiresFullText'] == true)
            _json(
              _db.select(
                'SELECT data FROM knowledge WHERE library=? AND document=? AND id=?',
                [e['libraryId'], e['documentId'], e['versionId']],
              ).single['data'],
            ),
      ],
    };
  }

  (Proposal, TaskSnapshot) _reviewSource(String w, String id) {
    final p = proposal(w, id).proposal;
    if (p.status != 'pending') {
      throw const LibraryFailure('proposal_unavailable', '提案已处理，不能继续审查。');
    }
    final request = p.context['taskRequest'];
    if (request is! String) throw const FormatException('提案缺少可核对的任务快照。');
    final snap = _stored(w, request);
    if (snap == null ||
        snap.id != p.context['taskSnapshotId'] ||
        !['proposeEdit', 'proposeChapter'].contains(snap.data['operation'])) {
      throw _sourceChanged;
    }
    verifyTask(snap, _sources(w));
    return (p, snap);
  }

  List<String> _restrictions(String w, TaskSnapshot snap) {
    final saved = _db.select(
      'SELECT limits FROM task_limits WHERE work=? AND request=?',
      [w, snap.data['request']],
    ).firstOrNull;
    return [
      ..._concealed(w, snap.data['number']),
      if (saved != null) ...List<String>.from(jsonDecode(saved['limits'])),
    ];
  }

  Json _reviewInput(WorkflowRequest q, String role) {
    final w = q.work;
    final (p, snap) = _reviewSource(w, _runRow(w, q.id)!['proposal']);
    final context = snap.project('reviewer');
    var candidate = p.body;
    final selection = context['selection'];
    if (selection != null) {
      final original = body(w, p.chapterId, selection['versionId']);
      final start = selection['start'] as int, end = selection['end'] as int;
      if (!candidate.startsWith(original.substring(0, start)) ||
          !candidate.endsWith(original.substring(end))) {
        throw _sourceChanged;
      }
      candidate = candidate.substring(
        start,
        candidate.length - (original.length - end),
      );
    }
    final input = <String, dynamic>{
      'work': w,
      'proposal': p.id,
      'snapshot': snap.id,
      'number': snap.data['number'],
      'instruction': snap.data['instruction'],
      'candidate': candidate,
      if (role == 'continuity') ...{
        'viewpoint': ?context['viewpoint'],
        'plans': context['selectedPlans'],
        'sources': <String, dynamic>{
          for (final (i, f) in (context['memory']['facts'] as List).indexed)
            'fact-$i': f,
          for (final (i, f) in (context['acceptedChapters'] as List).indexed)
            'chapter-$i': f,
          for (final (i, f) in (context['evidence'] as List).indexed)
            'evidence-$i': f,
          for (final (i, f) in (context['knowledgeDocuments'] as List).indexed)
            'document-$i': f,
        },
      },
    };
    if (_restrictions(w, snap).any(jsonEncode(input).contains)) {
      throw const LibraryFailure('visibility_conflict', '审查输入包含暂不揭示的信息。');
    }
    return input;
  }

  Future<void> _role(WorkflowRequest q, String role, NovelModel model) async {
    if (model is! WorkflowModel) {
      throw const LibraryFailure('model_unavailable', '当前模型不支持该角色。');
    }
    final plan = role == 'plan';
    final input = plan ? _planning(q) : _reviewInput(q, role);
    final units = rolePrompt(role).length + jsonEncode(input).length;
    final limit = model.inputLimitFor(ModelRole.parse(role));
    if (units > limit) {
      if (limit < 32000) {
        throw LibraryFailure(
          'input_budget',
          '角色输入超出 $limit 个 UTF-16 单元，请缩小范围。',
        );
      }
      throw _budgetFailure;
    }
    _startRole(q, role, {
      'units': units,
      'prompt': rolePrompt(role),
      'data': input,
    });
    final result = await _flowCall(
      _child(q),
      role,
      role,
      units,
      () => (model as WorkflowModel)
          .performRole(role, jsonDecode(jsonEncode(input)) as Json)
          .timeout(const Duration(seconds: 90)),
      input: input,
    );
    _transaction(() {
      if (plan) {
        if (revision != q.revision ||
            input['node'] != _active(q.work, covered(q.work)) ||
            (input['summaries'] as List).any((s) {
              final current = _tree(q.work, input['until'])[s['source']];
              return current == null || current.pick != s['variant'];
            })) {
          throw _sourceChanged;
        }
        final plans = _candidatePlans(q, result.rows);
        _advance(q.revision);
        for (final p in plans) {
          _product(q.work, 'plan', p.version, ModelRole.plan);
          _db.execute("INSERT INTO plans VALUES(?,?,?,?,?,'candidate',?)", [
            q.work,
            p.version,
            p.point,
            p.first,
            p.last,
            jsonEncode(p.toJson()),
          ]);
        }
        _finishRole(q.work, q.id, role, {
          'plans': plans.map((p) => p.toJson()).toList(),
        }, usage: result.usage);
      } else {
        final (_, snap) = _reviewSource(q.work, input['proposal']);
        if (snap.id != input['snapshot']) throw _sourceChanged;
        if (_restrictions(q.work, snap).any(jsonEncode(result.rows).contains)) {
          throw const LibraryFailure('visibility_conflict', '意见包含暂不揭示的信息。');
        }
        final notes = <Json>[];
        for (final row in result.rows) {
          object(row, {'quote', 'note', 'source'});
          final quote = readText(row['quote']),
              source = readText(row['source'], allowEmpty: true);
          final offset = (input['candidate'] as String).indexOf(quote);
          if (offset < 0 ||
              source != '' &&
                  (role != 'continuity' || input['sources'][source] == null)) {
            throw const FormatException('审查引文或来源不在固定输入中。');
          }
          notes.add({
            'quote': quote,
            'note': readText(row['note']),
            'start': offset,
            'end': offset + quote.length,
            if (source != '') 'source': source,
          });
        }
        _finishRole(q.work, q.id, role, {'notes': notes}, usage: result.usage);
      }
    });
  }

  List<ChapterPlan> _candidatePlans(WorkflowRequest q, List<Json> rows) {
    if (rows.length != q.options['count']) {
      throw const FormatException('返回的规划数量与要求不符。');
    }
    final plans = <ChapterPlan>[];
    for (final (i, row) in rows.indexed) {
      object(row, {'title', 'actors', 'requires', 'outcomes'});
      final n = (q.options['first'] as int) + i;
      final key = impactId('plan', [q.work, q.id, n]);
      plans.add(
        ChapterPlan.fromJson({
          ...row,
          'first': n,
          'last': n,
          'point': key,
          'version': '$key-v1',
          'dependencies': [],
        }),
      );
    }
    return plans;
  }
}
