part of 'sqlite_library.dart';

const _summaryRule = 'summary-v1';

/// A source identifies an immutable input tree. Planning titles and future
/// goals are deliberately absent, even for volumes with explicit boundaries.
class _Scope {
  _Scope(
    this.kind,
    this.first,
    this.last,
    this.children, {
    this.chapter,
    this.version,
  });
  final String kind;
  final int first, last;
  final String? chapter, version;
  final List<_Scope> children;
  late final List<String> inputs = [for (final c in children) c.source];
  late final slot = '$kind/$first';
  late final String source = _digest(
    jsonEncode([_summaryRule, kind, first, last, chapter, version, inputs]),
  );
  Json describe() => {
    'kind': kind,
    'first': first,
    'last': last,
    'source': source,
    'inputs': inputs,
    'chapter': ?chapter,
    'version': ?version,
    'rule': _summaryRule,
  };
}

extension Summaries on SqliteLibrary {
  Map<String, _Scope> _tree(String w, int? until) {
    if (_db.select('SELECT 1 FROM works WHERE id=?', [w]).isEmpty) {
      throw const LibraryFailure('target_missing', '作品不存在。');
    }
    final key = (w, until, revision);
    if (_scopeKey == key) return _scopes;
    final tree = <String, _Scope>{};
    _Scope add(_Scope s) => tree[s.source] = s;
    _Scope group(String kind, List<_Scope> items) {
      var layer = items;
      while (layer.length > 10) {
        final next = <_Scope>[];
        for (var i = 0; i < layer.length; i += 10) {
          final batch = layer.sublist(i, (i + 10).clamp(0, layer.length));
          next.add(
            add(_Scope('range', batch.first.first, batch.last.last, batch)),
          );
        }
        layer = next;
      }
      return add(_Scope(kind, layer.first.first, layer.last.last, layer));
    }

    final volumes = _volumes(w).iterator;
    var hasVolume = volumes.moveNext();
    final buckets = <(String, List<_Scope>)>[];
    (String, int)? previous;
    for (final row in _db.select(
      '''SELECT c.number,c.id,c.head FROM chapters c
        JOIN versions v ON v.work=c.work AND v.chapter=c.id AND v.id=c.head
        WHERE c.work=? AND v.blank=0 AND (? IS NULL OR c.number<=?) ORDER BY c.number''',
      [w, until, until],
    )) {
      final n = row['number'] as int;
      while (hasVolume && volumes.current.last < n) {
        hasVolume = volumes.moveNext();
      }
      final volume = hasVolume && volumes.current.covers(n)
          ? volumes.current
          : null;
      final key = volume == null
          ? ('range', (n - 1) ~/ 10)
          : ('volume', volume.first);
      final leaf = add(
        _Scope('chapter', n, n, [], chapter: row['id'], version: row['head']),
      );
      if (previous != key) buckets.add((key.$1, []));
      buckets.last.$2.add(leaf);
      previous = key;
    }
    if (buckets.isNotEmpty) {
      group('book', [
        for (final (kind, leaves) in buckets) group(kind, leaves),
      ]);
    }
    _scopeKey = key;
    return _scopes = tree;
  }

  Json summaries(String w, {int? until}) {
    final tree = _tree(w, until);
    final blurb = _db.select('SELECT source,content FROM blurbs WHERE work=?', [
      w,
    ]).firstOrNull;
    final root = tree.values.lastOrNull?.source;
    return {
      'work': w,
      'until': until,
      'root': root,
      if (until == null && blurb != null)
        'blurb': {'text': blurb['content'], 'current': blurb['source'] == root},
      'nodes': [
        for (final s in tree.values)
          {
            ...s.describe(),
            'status':
                _db.select(
                  'SELECT 1 FROM summaries WHERE work=? AND source=?',
                  [w, s.source],
                ).isNotEmpty
                ? 'ready'
                : _db.select(
                    'SELECT 1 FROM summaries WHERE work=? AND slot=? LIMIT 1',
                    [w, s.slot],
                  ).isNotEmpty
                ? 'stale'
                : 'missing',
          },
      ],
    };
  }

  String? _content(String w, String source) => _db.select(
    'SELECT content FROM summaries WHERE work=? AND source=?',
    [w, source],
  ).firstOrNull?['content'];

  void _saveBlurb(String w, Json j) {
    if (_tree(w, null).values.lastOrNull?.source != j['source'] ||
        _content(w, j['source']) == null) {
      throw const LibraryFailure('version_conflict', '作品摘要已变化，请重新预览。');
    }
    _db.execute('INSERT OR REPLACE INTO blurbs VALUES(?,?,?)', [
      w,
      j['source'],
      j['text'],
    ]);
  }

  Future<Json> derive(Json request, NovelModel? model) async {
    final kind = readText(request['kind']);
    Future<String> generate(List<String> inputs, String task) async {
      final limit = model?.inputLimitFor(summaryRole(task)) ?? 16000;
      if (summarySystem.length + summaryPrompt(task, inputs).length > limit) {
        throw const LibraryFailure('input_budget', '本步输入超过角色预算，请缩小范围或拆分内容。');
      }
      if (model is! SummaryModel) {
        throw const LibraryFailure('model_missing', '请先配置支持摘要的模型。');
      }
      try {
        return readText(await (model as SummaryModel).summarize(task, inputs));
      } on Object {
        throw const LibraryFailure('summary_failed', '生成失败，已完成的摘要可复用，请重试。');
      }
    }

    if (kind == 'document') {
      object(request, {
        'kind',
        'library',
        'document',
        'version',
        if (request.containsKey('instruction')) 'instruction',
      });
      final keys = [
        for (final k in ['library', 'document', 'version'])
          readText(request[k]),
      ];
      final row = _db
          .select(
            'SELECT data FROM knowledge WHERE library=? AND document=? AND id=?',
            keys,
          )
          .firstOrNull;
      if (row == null) {
        throw const LibraryFailure('target_missing', '找不到指定资料版本。');
      }
      final doc = KnowledgeVersion.fromJson(_json(row['data']));
      return {
        ...request,
        'text': await generate([
          doc.title,
          doc.body,
          if (request.containsKey('instruction'))
            readText(request['instruction']),
        ], kind),
      };
    }
    object(request, {'kind', 'work', 'source', 'until'});
    final w = readText(request['work']);
    final source = readText(request['source']);
    final until = request['until'] == null
        ? null
        : integer(request['until'], minimum: 1);
    final tree = _tree(w, until);
    final s = tree[source];
    const conflict = LibraryFailure('version_conflict', '摘要来源已变化，请刷新。');
    if (s == null) throw conflict;
    final cached = _content(w, source);
    final start = revision;
    if (kind == 'blurb') {
      if (until != null || s.kind != 'book' || cached == null) throw conflict;
      final text = await generate([cached], kind);
      if (start != revision &&
          _tree(w, null).values.lastOrNull?.source != source) {
        throw conflict;
      }
      return {...request, 'text': text};
    }
    if (kind != 'summary') throw const FormatException('未知摘要操作');
    if (cached != null) return {...request, 'text': cached, 'reused': true};
    final inputs = <String>[];
    if (s.chapter != null) {
      inputs.add(body(w, s.chapter!, s.version!));
    } else {
      for (final child in s.children) {
        final value = _content(w, child.source);
        if (value == null) {
          throw LibraryFailure(
            'summary_missing',
            '请先补建第 ${child.first}–${child.last} 章的摘要。',
          );
        }
        inputs.add(value);
      }
    }
    final key = (w, source);
    final result = _generating.putIfAbsent(key, () => generate(inputs, s.kind));
    late String text;
    try {
      text = await result;
    } finally {
      if (identical(_generating[key], result)) _generating.remove(key);
    }
    return _transaction(() {
      if (start != revision && !_tree(w, until).containsKey(source)) {
        throw conflict;
      }
      _db.execute('INSERT OR IGNORE INTO summaries VALUES(?,?,?,?,?,?)', [
        w,
        source,
        s.slot,
        jsonEncode(s.describe()),
        _summaryRule,
        text,
      ]);
      return {...request, 'text': _content(w, source)!, 'reused': false};
    });
  }
}
