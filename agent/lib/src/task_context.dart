part of 'sqlite_library.dart';

// Only metadata is needed for version validation and selection. The materialized
// directory avoids reading every historical knowledge body on each task.
const _taskSchema = r'''
CREATE TABLE IF NOT EXISTS knowledge_directory(library TEXT,document TEXT,id TEXT,data TEXT,PRIMARY KEY(library,document,id));
CREATE TRIGGER IF NOT EXISTS directory_entry AFTER INSERT ON knowledge
BEGIN
 INSERT INTO knowledge_directory VALUES(new.library,new.document,new.id,json_set(new.data,'$.body','…'));
END;
INSERT INTO knowledge_directory SELECT library,document,id,json_set(data,'$.body','…')
 FROM knowledge k WHERE NOT EXISTS(SELECT 1 FROM knowledge_directory d WHERE d.library=k.library AND d.document=k.document AND d.id=k.id);
CREATE TABLE IF NOT EXISTS task_inputs(work TEXT,request TEXT,signature TEXT,id TEXT,root TEXT REFERENCES objects(hash),PRIMARY KEY(work,request),UNIQUE(work,id));
CREATE TABLE IF NOT EXISTS task_calls(work TEXT,request TEXT,attempt INTEGER,usage TEXT,PRIMARY KEY(work,request,attempt));
''';

const _budgetFailure = LibraryFailure(
  'input_budget',
  '任务输入超出 32,000 个 UTF-16 单元，请缩小选段、资料或任务范围。',
);
const _sourceChanged = LibraryFailure('version_conflict', '任务依据已变化，请重新发起。');

Iterable<String> _hiddenWords(String? words) => (words ?? '')
    .split(RegExp('[、,，\n]'))
    .map((v) => v.trim())
    .where((v) => v.isNotEmpty);

Json _fragment(Chapter c, String text, int start, int end) {
  bool splits(int i) =>
      i > 0 &&
      i < text.length &&
      text.codeUnitAt(i) >= 0xdc00 &&
      text.codeUnitAt(i) <= 0xdfff;
  start = start.clamp(0, text.length);
  end = end.clamp(start, text.length);
  if (splits(start)) start++;
  if (splits(end)) end--;
  return {
    'chapterId': c.id,
    'number': c.number,
    'versionId': c.head,
    'start': start,
    'end': end,
    'body': text.substring(start, end),
  };
}

extension TaskContexts on SqliteLibrary {
  bool hasBlank(String work) => _db
      .select(
        '''SELECT 1 FROM chapters c JOIN versions v
    ON v.work=c.work AND v.chapter=c.id AND v.id=c.head WHERE c.work=? AND v.blank=1 LIMIT 1''',
        [work],
      )
      .isNotEmpty;

  List<String> _concealed(String w, int n) => [
    for (final row in _db.select(
      "SELECT data FROM plans WHERE work=? AND first>? AND status='selected' ORDER BY version",
      [w, n],
    ))
      ...ChapterPlan.fromJson(_json(row['data'])).conceal,
  ];

  String _policyKey(String w, int n, List<String> concealed) {
    final ids = <String>[
      // A pre-upgrade proposal may have been written without one of the items.
      if (_db.select(
        'SELECT 1 FROM inventory_projection WHERE work=? AND first<=?',
        [w, n],
      ).isNotEmpty)
        'inventory-v2',
      for (final r in _db.select(
        '''SELECT r.id FROM impact_rules r JOIN plans p
        ON p.work=r.work AND r.target='plan:'||p.version
        WHERE p.work=? AND p.first<=? AND p.last>=? AND p.status='selected'
        AND r.status='active' ORDER BY r.id''',
        [w, n, n],
      ))
        r['id'] as String,
    ];
    return _digest(jsonEncode(ids.isEmpty ? concealed : [concealed, ids]));
  }

  /// Search through the effective state only. Never fall forward to the most
  /// recent checkpoint, or include another observer's private knowledge.
  List<Json> _visible(
    String w,
    int until,
    String? viewer,
    List<String> hidden,
  ) {
    if (until == 0) return [];
    final state = stateAt(w, until);
    final uncertain = <int>{};
    final disputed = <(int, int)>{};
    for (final row in _db.select(
      'SELECT number,data FROM impact_reviews WHERE work=? AND number<=? AND decision IS NULL',
      [w, until],
    )) {
      final issue = _json(row['data']);
      final n = row['number'] as int;
      final evidence = issue['event'];
      if (evidence == null || evidence['node'] != _active(w, n)) {
        uncertain.add(n);
      } else {
        disputed.add((n, evidence['event']));
      }
    }
    return [
      for (final v in state.values)
        if (!uncertain.contains(v['number']) &&
            !disputed.contains((v['number'], v['event'])) &&
            (viewer == null ||
                v['observer'] == viewer ||
                v['observer'] == null &&
                    (v['actors'] as List).contains(viewer)) &&
            !hidden.any(jsonEncode(v).contains))
          v as Json,
    ]..sort((a, b) => (b['number'] as int).compareTo(a['number']));
  }

  Json _premise(String w, String version, int until) {
    final plan = _plan(w, version);
    final fulfilled = {
      for (final row in _db.select(
        '''SELECT DISTINCT outcome FROM outcome_links l
      JOIN active_nodes a ON a.work=l.work AND a.node=l.node
      WHERE l.work=? AND l.plan=? AND a.number<=?''',
        [w, version, until],
      ))
        row['outcome'] as int,
    };
    return {
      'version': version,
      'confirmed': [
        for (final (i, v) in plan.outcomes.indexed)
          if (fulfilled.contains(i)) v,
      ],
      'unverified': [
        for (final (i, v) in plan.outcomes.indexed)
          if (!fulfilled.contains(i)) v,
      ],
    };
  }

  Json inspectPoint(
    String w,
    int until, {
    String? viewer,
    int? forecast,
    String? subject,
  }) {
    if (viewer != null && forecast != null) {
      throw const FormatException('未来规划仅供作者查看，请清空人物视角后再对照。');
    }
    if (until < 0 ||
        forecast != null && forecast <= until ||
        _db.select('SELECT 1 FROM works WHERE id=?', [w]).isEmpty) {
      throw const FormatException('作品或叙事时点错误');
    }
    final facts = _visible(w, until, viewer, _concealed(w, until));
    return {
      'work': w,
      'until': until,
      'viewpoint': viewer,
      'facts': [
        for (final f in facts)
          if (subject == null || f['subject'] == subject) f,
      ],
      if (forecast != null)
        'hypotheses': [
          for (final p in chosen(w, forecast))
            {
              'status': 'planned',
              'plan': p,
              'unverified': p['requires'],
              'premises': [
                for (final version in p['dependencies'])
                  _premise(w, version, until),
              ],
            },
        ],
    };
  }

  TaskSnapshot? _stored(String w, String request) {
    final row = _db.select(
      'SELECT id,root FROM task_inputs WHERE work=? AND request=?',
      [w, request],
    ).firstOrNull;
    if (row == null) return null;
    final raw =
        _unpack(jsonDecode(_get(row['root'], request)), request) as Json;
    final snapshot = TaskSnapshot.fromJson(raw);
    if (snapshot.id != row['id'] ||
        snapshot.basis.workId != w ||
        snapshot.data['request'] != request) {
      throw const FormatException('快照身份不匹配');
    }
    return snapshot;
  }

  Json taskDetails(String w, String request) {
    final snapshot = _stored(w, request);
    if (snapshot == null) {
      throw const LibraryFailure('target_missing', '本轮没有已固定的任务快照。');
    }
    return {
      'work': w,
      'request': request,
      'snapshot': snapshot.data,
      'bindingId':
          actionBinding(request) ??
          (_binding(_bindingId('workflow', request)) == null
              ? null
              : _bindingId('workflow', request)),
      'attempts': [
        for (final r in _db.select(
          'SELECT attempt,usage FROM task_calls WHERE work=? AND request=? ORDER BY attempt',
          [w, request],
        ))
          {
            'attempt': r['attempt'],
            'usage': r['usage'] == null ? null : _json(r['usage']),
          },
      ],
    };
  }

  bool hasDiscussionInput(LibraryCommand command) {
    final source = DiscussionSource.fromJson(command.payload['source']);
    final row = _db.select(
      'SELECT data FROM discussions WHERE work=? AND id=?',
      [source.workId, source.discussionId],
    ).firstOrNull;
    if (row == null) return false;
    final discussion = Discussion.fromJson(_json(row['data']));
    final turn = discussion.turns
        .where(
          (t) =>
              t.assistantMessageId == source.messageId ||
              t.authorMessageId == source.messageId,
        )
        .firstOrNull;
    return turn != null &&
        _db.select('SELECT 1 FROM task_inputs WHERE work=? AND request=?', [
          source.workId,
          turn.requestId,
        ]).isNotEmpty;
  }

  Json? discussionInput(String w, String request, LibraryWorkspace base) {
    final snap = _stored(w, request);
    if (snap == null) return null;
    verifyTask(snap, base);
    return {
      ...snap.project('discussion'),
      'taskSnapshotId': snap.id,
      'taskRequest': request,
    };
  }

  void verifyTask(TaskSnapshot s, LibraryWorkspace base) {
    final j = s.data, w = s.basis.workId;
    // v0.3.0 read labels could be the scope (book/range/volume). Check
    // the actual pinned inputs, including selections omitted from generation.
    final summaries = [
      for (final step in [j['selection'], j['generation']])
        if (step != null) ...?step['input']['summaries'] as List?,
    ];
    if (summaries.isNotEmpty) {
      final tree = _tree(w, j['until']);
      if (summaries.any(
        (r) =>
            !tree.containsKey(r['source']) ||
            tree[r['source']]!.pick != r['variant'] ||
            _content(w, r['source']) == null,
      )) {
        throw _sourceChanged;
      }
    }
    final versions = chosen(w, j['number']).map((p) => p['version']).toList();
    if (!base.isBasisCurrent(s.basis) ||
        _active(w, j['until']) != j['node'] ||
        jsonEncode(versions) != jsonEncode(j['plans']) ||
        _policyKey(w, j['number'], _concealed(w, j['number'])) != j['policy']) {
      throw _sourceChanged;
    }
  }

  void verifyProposal(Json context, LibraryWorkspace base, String w) {
    final snapshot = _stored(w, context['taskRequest']);
    if (snapshot == null || snapshot.id != context['taskSnapshotId']) {
      throw _sourceChanged;
    }
    verifyTask(snapshot, base);
  }

  Future<T> invokeTask<T>(
    TaskSnapshot s,
    Future<T> Function() invoke, {
    String? withhold,
  }) async {
    final key = [s.basis.workId, s.data['request']];
    final n =
        _db
                .select(
                  'SELECT count(*) AS n FROM task_calls WHERE work=? AND request=?',
                  key,
                )
                .single['n']
            as int;
    _db.execute('INSERT INTO task_calls VALUES(?,?,?,NULL)', [...key, n + 1]);
    late final T value;
    try {
      value = await _flowCall(
        s.data['request'],
        s.data['operation'] == 'sendDiscussionMessage'
            ? 'discussion'
            : s.data['operation'] == 'proposeEdit'
            ? 'edit'
            : 'write',
        'generation',
        s.data['generation']['units'],
        invoke,
        input: s.data['generation']['input'],
      );
    } on DeepSeekFailure catch (e) {
      _db.execute(
        'UPDATE task_calls SET usage=? WHERE work=? AND request=? AND attempt=?',
        [jsonEncode(e.usage), ...key, n + 1],
      );
      rethrow;
    }
    _db.execute(
      'UPDATE task_calls SET usage=? WHERE work=? AND request=? AND attempt=?',
      [jsonEncode(value is ModelDraft ? value.usage : const {}), ...key, n + 1],
    );
    final output = value is ModelDraft
        ? [value.title, value.body]
        : [value.toString()];
    final forbidden = [
      ..._concealed(s.basis.workId, s.data['number']),
      ..._hiddenWords(withhold),
    ];
    if (forbidden.any((word) => output.any((text) => text.contains(word)))) {
      throw const LibraryFailure(
        'visibility_conflict',
        '模型结果含暂不揭示的信息，未采纳本次输出。',
      );
    }
    return value;
  }

  List<Json> _synopses(String w, int until, List<String> warnings) {
    if (until == 0) return [];
    final tree = _tree(w, until);
    final root = tree.values.lastOrNull;
    if (root == null) return [];
    final result = <Json>[];
    for (final s in [root, ...root.children.reversed]) {
      final text = _content(w, s.source);
      if (text == null) continue;
      result.add({
        'kind': s.kind,
        'first': s.first,
        'last': s.last,
        'source': s.source,
        'text': text,
        'variant': ?s.pick,
      });
      if (result.length == 3) break;
    }
    if (result.isEmpty || result.first['kind'] != 'book') {
      warnings.add('截至第 $until 章的作品摘要缺失或过期，可在分层摘要中按需补建。');
    }
    return result;
  }

  Future<PreparedKnowledge> prepareTask(
    LibraryWorkspace base,
    LibraryCommand command,
    NovelModel model, {
    Json? selection,
    Discussion? discussion,
    DiscussionTurn? turn,
  }) async {
    final w = command.target.workId!, request = command.requestId;
    final owner = base.work(w);
    final basis = turn?.basis ?? base.captureBasis(w);
    final task = command.operation;
    final edit = task == 'proposeEdit';
    final generationRole = discussion != null
        ? ModelRole.discussion
        : edit
        ? ModelRole.edit
        : ModelRole.write;
    final instruction = readText(
      command.payload[discussion == null ? 'instruction' : 'body'],
    );
    final existing = _stored(w, request);
    if (existing != null) {
      if (_db.select(
            'SELECT signature FROM task_inputs WHERE work=? AND request=?',
            [w, request],
          ).single['signature'] !=
          command.fingerprint) {
        throw const LibraryFailure('request_conflict', '同一请求不能更改固定的任务输入。');
      }
      verifyTask(existing, base);
      return _prepared(existing);
    }
    final target = selection?['chapterId'] ?? discussion?.chapterId;
    final n = target == null
        ? owner.chapters.length + (discussion == null ? 1 : 0)
        : owner.chapters.firstWhere((c) => c.id == target).number;
    final until = discussion != null ? n : n - 1;
    final node = _active(w, until);
    final viewer = command.payload['viewpoint'] as String?;
    final policy = _concealed(w, n);
    final hidden = [...policy, ..._hiddenWords(command.payload['withhold'])];
    bool blocked(Object? value) =>
        hidden.isNotEmpty && hidden.any(jsonEncode(value).contains);
    const denied = LibraryFailure(
      'visibility_conflict',
      '任务要求或必要输入包含暂不揭示的信息，请检查视角、选段或计划。',
    );
    if (blocked(instruction) || blocked(selection) || blocked(viewer)) {
      throw denied;
    }
    final warnings = <String>[];
    final reads = <Json>[];
    final plans = chosen(w, n);
    final goals = [
      for (final p in plans) ({...p}..remove('conceal')),
    ];
    if (blocked(goals)) throw denied;
    final visible = node == null
        ? <Json>[]
        : _visible(w, until, viewer, hidden);
    if (node == null && until > 0) warnings.add('第 $until 章的记忆尚未补建，未引用失效事实。');
    final focus = [
      instruction,
      for (final p in goals) ...(p['actors'] as List).cast<String>(),
    ].join(' ');
    final facts = <Json>[];
    for (final relevant in [true, false]) {
      for (final v in visible) {
        if (facts.length == 16) break;
        if ((focus.contains(v['subject']) ||
                (v['actors'] as List).any((a) => focus.contains(a))) !=
            relevant) {
          continue;
        }
        facts.add({
          for (final k in [
            'subject',
            'property',
            'observer',
            'value',
            'number',
            'node',
            'event',
          ])
            k: v[k],
        });
      }
    }
    if (visible.length > facts.length) {
      warnings.add('按相关性与时间选取了 ${facts.length} / ${visible.length} 条可见状态。');
    }
    if (viewer != null) warnings.add('人物视角排除全知摘要与其他人物的私有认知。');
    final fragments = <Json>[];
    if (edit) {
      final c = owner.chapters[n - 1];
      fragments.add(
        _fragment(
          c,
          c.body,
          (selection!['start'] as int) - 400,
          (selection['end'] as int) + 400,
        ),
      );
    } else if (until > 0) {
      final c = owner.chapters[until - 1];
      final raw = body(w, c.id, c.head);
      fragments.add(
        _fragment(
          c,
          raw,
          raw.length - (discussion == null ? 800 : 1600),
          raw.length,
        ),
      );
    }
    if (blocked(fragments)) throw denied;
    for (final f in fragments) {
      reads.add({
        'kind': 'chapter',
        'reason': edit ? '选段与邻文' : '截止章末尾',
        'localUnits': edit ? owner.chapters[n - 1].body.length : f['end'],
        ...({...f}..remove('body')),
      });
    }
    final summaries = viewer != null
        ? <Json>[]
        : _synopses(w, until, warnings).where((s) => !blocked(s)).toList();
    for (final s in summaries) {
      reads.add({
        ...({...s}..remove('text')),
        'kind': 'summary',
        'scope': s['kind'],
        'reason': '定位已发生事件',
      });
    }
    for (final p in goals) {
      reads.add({'kind': 'plan', 'version': p['version'], 'reason': '本章选定目标'});
    }
    if (node != null) {
      reads.add({
        'kind': 'memory',
        'node': node,
        'count': facts.length,
        'reason': '截止章有效状态',
      });
    }
    final messages = discussion?.messages.reversed
        .take(7)
        .toList()
        .reversed
        .map((m) => m.toJson())
        .where((m) => !blocked(m))
        .toList();
    if (messages != null) {
      for (final m in messages) {
        reads.add({'kind': 'message', 'id': m['id'], 'reason': '当前讨论最近轮次'});
      }
    }
    final common = <String, dynamic>{
      'workId': w,
      'until': until,
      'viewpoint': ?viewer,
      'selection': ?selection,
      'acceptedChapters': fragments,
      'selectedPlans': goals,
      'memory': {'id': node, 'facts': facts},
      'summaries': summaries,
      'discussionMessages': ?messages,
    };
    // Drop optional background before refusing mandatory material. Inputs
    // are copied per step so generation cannot rewrite a completed selection.
    int fit(Json input, int Function() measure, String label, ModelRole role) {
      final limit = model.inputLimitFor(role);
      var units = measure();
      final discarded = <String>[];
      while (units > limit) {
        final recent = input['discussionMessages'] as List?;
        final abstracts = input['summaries'] as List;
        if (recent != null && recent.length > 1) {
          final count = recent.length >= 3 ? 2 : 1;
          input['discussionMessages'] = recent.skip(count).toList();
          discarded.add('较早消息');
        } else if (abstracts.isNotEmpty) {
          input['summaries'] = abstracts.take(abstracts.length - 1).toList();
          discarded.add('辅助摘要');
        } else {
          if (limit < 32000) {
            throw LibraryFailure(
              'input_budget',
              '$label必要输入超出 $limit 个 UTF-16 单元，请缩小范围。',
            );
          }
          throw _budgetFailure;
        }
        units = measure();
      }
      if (discarded.isNotEmpty) {
        warnings.add('$label为保留必要输入已省略${discarded.toSet().join("、")}。');
      }
      return units;
    }

    final catalog = <Json>[];
    for (final entry in knowledgeCatalog(base, basis)) {
      if (blocked(entry)) {
        if (entry['requiresFullText'] == true) {
          throw LibraryFailure(
            'visibility_conflict',
            '必读资料 ${entry["documentId"]} 的目录包含暂不揭示的信息，请调整采用版本。',
          );
        }
        warnings.add('一项可选资料因揭示限制未进入目录。');
        continue;
      }
      catalog.add(entry);
    }
    final evidence = <String, Json>{};
    for (final v in visible) {
      if (evidence.length == 12) break;
      if (v['number'] == until ||
          !facts.any(
            (f) => f['node'] == v['node'] && f['event'] == v['event'],
          )) {
        continue;
      }
      evidence['evidence:${evidence.length}'] = v;
    }
    final selected = <String>{
      for (final e in catalog)
        if (e['requiresFullText'] == true) e['key'],
    };
    final extras = <String>{};
    final legacy = turn?.readDocuments;
    if (legacy != null) {
      for (final ref in legacy) {
        final key = knowledgeKey(ref);
        if (!catalog.any((v) => v['key'] == key)) throw denied;
        selected.add(key);
      }
    }
    Json? selectionStep;
    if (legacy == null &&
        (catalog.any((e) => e['requiresFullText'] == false) ||
            evidence.isNotEmpty && model is KnowledgeSelector)) {
      if (model is! KnowledgeSelector) {
        throw const LibraryFailure('model_unavailable', '模型不支持按目录选材。');
      }
      final directory = <String, dynamic>{
        ...common,
        'task': task,
        'knowledgeCatalog': catalog,
        'evidenceCatalog': [
          for (final e in evidence.entries)
            {
              'key': e.key,
              'number': e.value['number'],
              'subject': e.value['subject'],
              'property': e.value['property'],
            },
        ],
      };
      if (blocked(directory)) throw denied;
      final units = fit(
        directory,
        () =>
            selectionSystem.length +
            selectionPrompt(directory, instruction).length,
        '选材',
        ModelRole.selection,
      );
      final result = await _flowCall(
        request,
        generationRole.name,
        'selection',
        units,
        () async {
          final result = await (model as KnowledgeSelector).selectKnowledge(
            directory,
            instruction,
          );
          final evidenceKeys = <String>{};
          if (result.keys.toSet().length != result.keys.length) {
            throw const LibraryFailure('invalid_selection', '选材包含重复键。');
          }
          for (final key in result.keys) {
            if (evidence.containsKey(key)) {
              evidenceKeys.add(key);
            } else if (catalog.any((e) => e['key'] == key)) {
              continue;
            } else {
              throw const LibraryFailure('invalid_selection', '模型请求了目录以外的来源。');
            }
          }
          if (evidenceKeys.length > 2) {
            throw const LibraryFailure('input_budget', '每轮最多补读两处原文。');
          }
          return result;
        },
        input: directory,
      );
      if (revision != base.revision) throw _sourceChanged;
      selectionStep = {
        'input': directory,
        'units': units,
        'usage': result.usage,
      };
      for (final key in result.keys) {
        (evidence.containsKey(key) ? extras : selected).add(key);
      }
    }
    final documents = <Json>[];
    final references = <Json>[];
    for (final e in catalog.where((e) => selected.contains(e['key']))) {
      final ref = {
        for (final k in ['libraryId', 'documentId', 'versionId']) k: e[k],
      };
      final row = _db
          .select(
            'SELECT data FROM knowledge WHERE library=? AND document=? AND id=?',
            ref.values.toList(),
          )
          .single;
      final version = _json(row['data']);
      final doc = KnowledgeVersion.fromJson(version);
      if (doc.id != ref['versionId'] ||
          jsonEncode(
                knowledgeCatalogEntry(DocumentReference.fromJson(ref), doc),
              ) !=
              jsonEncode(e)) {
        throw _sourceChanged;
      }
      if (blocked(version)) {
        throw LibraryFailure(
          'visibility_conflict',
          '资料 ${ref["documentId"]} 含暂不揭示的信息，请调整采用版本或范围。',
        );
      }
      documents.add({...ref, 'version': version});
      references.add(ref);
      reads.add({
        'kind': 'document',
        ...ref,
        'localUnits': doc.body.length,
        'reason': e['requiresFullText'] == true ? '必读或无简介' : '模型选中',
      });
    }
    final supplements = <Json>[];
    for (final key in extras) {
      final v = evidence[key]!;
      final c = owner.chapters[(v['number'] as int) - 1];
      if (c.id != v['chapterId'] || c.head != v['versionId']) {
        throw _sourceChanged;
      }
      final quote = ChapterEvidence.fromJson(v['evidence']);
      final original = body(w, c.id, c.head);
      quote.verify(original);
      final margin = viewer == null ? 160 : 0;
      final part = _fragment(
        c,
        original,
        quote.start - margin,
        quote.end + margin,
      );
      if ((part['body'] as String).length > 800) throw _budgetFailure;
      if (blocked(part)) throw denied;
      supplements.add({...part, 'key': key});
      reads.add({
        'kind': 'evidence',
        'reason': '模型申请核对记忆原文',
        'localUnits': original.length,
        'key': key,
        ...({...part}..remove('body')),
      });
    }
    final input = <String, dynamic>{
      ...common,
      'knowledgeDocuments': documents,
      'readDocuments': references,
      'evidence': supplements,
    };
    if (blocked(input)) throw denied;
    final units = fit(
      input,
      () => taskUnits(task, input, instruction),
      '生成',
      generationRole,
    );
    bool includes(Json step, Json read) {
      if (read['kind'] == 'summary') {
        return (step['summaries'] as List).any(
          (v) => v['source'] == read['source'],
        );
      }
      if (read['kind'] == 'message') {
        return (step['discussionMessages'] as List).any(
          (v) => v['id'] == read['id'],
        );
      }
      return false;
    }

    for (final r in reads.where(
      (r) => r['kind'] == 'message' || r['kind'] == 'summary',
    )) {
      r['steps'] = [
        if (selectionStep != null && includes(selectionStep['input'], r)) '选材',
        if (includes(input, r)) '生成',
      ];
    }
    reads.removeWhere(
      (r) => r['steps'] != null && (r['steps'] as List).isEmpty,
    );
    if (revision != base.revision || _active(w, until) != node) {
      throw _sourceChanged;
    }
    final data = <String, dynamic>{
      'basis': basis.toJson(),
      'operation': task,
      'request': request,
      'number': n,
      'until': until,
      'node': node,
      'provider': model.roleProvider(generationRole),
      'policy': _policyKey(w, n, policy),
      'plans': [for (final p in plans) p['version']],
      'reads': reads,
      'warnings': warnings,
      'instruction': instruction,
      'selection': selectionStep,
      'generation': {
        'input': input,
        'units': units,
        'usage': <String, dynamic>{},
      },
    };
    final snapshot = TaskSnapshot.fromJson({
      'id': _digest(jsonEncode(data)),
      ...data,
    });
    _transaction(() {
      _db.execute('INSERT INTO task_limits VALUES(?,?,?)', [
        w,
        request,
        jsonEncode(_hiddenWords(command.payload['withhold']).toList()),
      ]);
      _db.execute('INSERT INTO task_inputs VALUES(?,?,?,?,?)', [
        w,
        request,
        command.fingerprint,
        snapshot.id,
        _put(jsonEncode(_pack(snapshot.data))),
      ]);
    });
    return _prepared(snapshot);
  }

  PreparedKnowledge _prepared(TaskSnapshot s) {
    final input = s.project(
      s.data['operation'] == 'sendDiscussionMessage' ? 'discussion' : 'writer',
    );
    return PreparedKnowledge(
      input,
      items(input['readDocuments'], DocumentReference.fromJson),
      s.data['selection']?['usage'] ?? {},
      snapshot: s,
    );
  }
}
