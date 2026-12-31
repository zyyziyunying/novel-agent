part of 'sqlite_library.dart';

// Only structured grants confer capabilities. Recognised negative instructions
// can narrow them; prose, skills, and reports cannot add a capability.
List<String> _narrow(Iterable ceiling, Json command) {
  final rights = ceiling.cast<String>().toSet();
  if (command['grants'] case final List requested) {
    rights.retainAll(requested);
  }
  final text = (command['text'] as String? ?? '').replaceAll(RegExp(r'\s'), '');
  if (RegExp('禁止|不要|不得|不许|勿|无需|别').hasMatch(text)) {
    if (RegExp(
      '(?:禁止|不要|不得|不许|勿|无需|别)[^，。；]{0,10}(?:委派|找人|找其他|(?:请|让|找)(?:别人|他人|其他人)|盲读|外包|子任务|另请)',
    ).hasMatch(text)) {
      rights.remove('delegate');
    }
    if (RegExp('(?:禁止|不要|不得|不许|勿|无需|别)[^，。；]{0,10}(?:试稿|试写)').hasMatch(text)) {
      rights.remove('draft');
    }
    if (RegExp(
      '(?:禁止|不要|不得|不许|勿|无需|别)[^，。；]{0,10}(?:转授|转交|分享)',
    ).hasMatch(text)) {
      rights.remove('share');
    }
    if (RegExp('(?:禁止|不要|不得|不许|勿|无需|别)(调查|查证|查阅|搜索)').hasMatch(text)) {
      rights.removeAll(['read', 'reference', 'memory']);
    }
    if (RegExp('(?:禁止|不要|不得|不许|勿|无需|别)(?:再)?改').hasMatch(text)) {
      rights.remove('edit');
    }
  }
  if (RegExp('只(?:答|诊断|指出|分析|建议|讨论|查证|提建议)|不改(?:写|稿|正文)').hasMatch(text)) {
    rights.remove('edit');
  }
  if (!rights.contains('delegate')) rights.removeAll(['share', 'draft']);
  if (!rights.contains('edit')) rights.remove('draft');
  return rights.toList()..sort();
}

const _visibility = LibraryFailure(
  'visibility_conflict',
  '必要输入或改动涉及暂不揭示的信息，请检查选段与计划。',
);

bool _blocked(List<String> hidden, Object? value) {
  if (hidden.isEmpty) return false;
  return switch (value) {
    String v => hidden.any(v.contains),
    Map m => _blocked(hidden, m.keys) || _blocked(hidden, m.values),
    Iterable list => list.any((v) => _blocked(hidden, v)),
    _ => false,
  };
}

// Existing occurrences outside the replacement are not authored by this turn.
// Include both seams, including overlaps that start within another match.
String _checkedBody(Selection s, String fragment, List<String> hidden) {
  final full = s.replace(fragment);
  if (full == s.body || full.trim().isEmpty) throw _invalidDraft;
  for (final word in hidden) {
    for (
      var i = (s.start - word.length + 1).clamp(0, s.start);
      i < s.start + fragment.length;
      i++
    ) {
      if (full.startsWith(word, i)) throw _visibility;
    }
  }
  return full;
}

extension AuthorMaterials on SqliteLibrary {
  /// Offline measurements only. No source text or new grant leaves the lab.
  Json profileAuthorContext(String w, String chapter) {
    _labOnly();
    final watch = Stopwatch()..start();
    final basis = _basis(w, chapter);
    final key = digest(basis);
    final basisUs = watch.elapsedMicroseconds;
    watch.reset();
    final int n = basis['number'];
    final grants = _materials(w, {
      'basis': basis,
      'grants': ['read'],
    }, _concealed(w, n));
    final catalog = ReadingRoom(w, n, grants).catalog;
    final catalogUs = watch.elapsedMicroseconds;
    return {
      'basisDigest': key,
      'heads': basis['heads'].length,
      'basisBytes': utf8.encode(jsonEncode(basis)).length,
      'basisUs': basisUs,
      'catalogBytes': utf8.encode(jsonEncode(catalog)).length,
      'catalogDigest': digest(catalog),
      'catalogUs': catalogUs,
    };
  }

  List<Passage> _materials(
    String w,
    Json c,
    List<String> hidden, {
    Map<(String, int, String), String>? ids,
  }) {
    if (c['history'] != null) return _historyPassages(w, c, hidden, ids);
    final int n = c['basis']['number'];
    final List rights = c['grants'];
    final String? observer = c['observer'];
    final grants = <Passage>[];
    if (rights.contains('read') && observer == null) {
      for (final r in _db.select(
        'SELECT c.id,c.head,c.number,v.units FROM chapters c JOIN versions v ON v.work=c.work AND v.chapter=c.id AND v.id=c.head WHERE c.work=? AND c.number<? ORDER BY c.number DESC LIMIT 8',
        [w, n],
      )) {
        final int units = r['units'];
        if (units == 0 || units > 4096) continue;
        final String ch = r['id'], v = r['head'];
        ids?[('prose', r['number'], v)] = ch;
        grants.add(
          Passage(
            work: w,
            chapter: r['number'],
            version: v,
            start: 0,
            end: units,
            readerVisible: true,
            transferable: rights.contains('share'),
            load: () {
              final text = body(w, ch, v);
              return hidden.any(text.contains) ? null : text;
            },
          ),
        );
      }
    }
    // Private facts, adopted references and plans never transfer to a reader.
    if (rights.contains('memory') && n > 1 && _active(w, n - 1) != null) {
      for (final f in _visible(w, n - 1, observer, hidden).take(16)) {
        if (_blocked(hidden, f)) continue;
        final text = jsonEncode({
          for (final k in ['subject', 'property', 'value', 'observer']) k: f[k],
        });
        if (text.length > 4096) continue;
        ids?[(
              observer == null ? 'memory' : 'fact',
              f['number'],
              "${f['node']}/${f['event']}",
            )] =
            f['node'];
        grants.add(
          Passage(
            work: w,
            chapter: f['number'],
            version: "${f['node']}/${f['event']}",
            start: 0,
            end: text.length,
            source: observer == null ? Source.memory : Source.fact,
            observer: observer,
            load: () => text,
          ),
        );
      }
    }
    if (rights.contains('reference') && observer == null) {
      for (final plan in chosen(w, n)) {
        final safe = {...plan}..remove('conceal');
        if (_blocked(hidden, safe)) continue;
        final text = jsonEncode(safe);
        if (text.length > 4096 || hidden.any(text.contains)) continue;
        ids?[('plan', n, plan['version'])] = plan['point'];
        grants.add(
          Passage(
            work: w,
            chapter: n,
            version: plan['version'],
            start: 0,
            end: text.length,
            source: Source.plan,
            load: () => text,
          ),
        );
      }
      final links = items(
        jsonDecode(_one('SELECT links FROM works WHERE id=?', [w])['links']),
        LibraryLink.fromJson,
      );
      for (final ref in links.expand((l) => l.references).take(16)) {
        final params = [ref.libraryId, ref.documentId, ref.versionId];
        if (_blocked(hidden, params)) continue;
        final row = _db
            .select(
              "SELECT length(CAST(json_extract(data,'\$.body') AS BLOB)) bytes FROM knowledge WHERE library=? AND document=? AND id=?",
              params,
            )
            .firstOrNull;
        if (row == null || row['bytes'] > 12288) continue;
        final raw = _json(
          _one(
            'SELECT data FROM knowledge WHERE library=? AND document=? AND id=?',
            params,
          )['data'],
        );
        final doc = KnowledgeVersion.fromJson(raw);
        if (doc.id != ref.versionId ||
            doc.body.isEmpty ||
            doc.body.length > 4096 ||
            _blocked(hidden, raw)) {
          continue;
        }
        grants.add(
          Passage(
            work: w,
            chapter: n,
            version: ref.versionId,
            start: 0,
            end: doc.body.length,
            document: ref,
            source: Source.document,
            load: () => doc.body,
          ),
        );
      }
    }
    return grants;
  }

  Json _source(String w, Json hit) => {
    if (hit['source'] == 'prose')
      'id': _one('SELECT id FROM chapters WHERE work=? AND number=?', [
        w,
        hit['chapter'],
      ])['id'],
    for (final k in [
      'chapter',
      'version',
      'start',
      'end',
      'source',
      'observer',
      'document',
    ])
      if (hit.containsKey(k)) k: hit[k],
    'digest': digest(hit['quote']),
  };

  void _verifySources(String w, Json proof, List<String> hidden) {
    final List deps = proof['dependencies'];
    if (deps.isEmpty && proof['history'] == null) return;
    final materials = _materials(w, proof, hidden);
    for (final hit in deps) {
      final g = materials
          .where(
            (g) =>
                g.source.name == hit['source'] &&
                g.pin.entries.every((p) => hit[p.key] == p.value),
          )
          .firstOrNull;
      final text = g?.load();
      if (g == null ||
          text == null ||
          digest(
                _source(w, {...g.pin, 'source': g.source.name, 'quote': text}),
              ) !=
              digest(hit)) {
        throw _invalidDraft;
      }
    }
  }
}
