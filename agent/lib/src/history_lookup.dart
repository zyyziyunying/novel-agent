part of 'sqlite_library.dart';

/// Host-only. No request JSON, model action or ordinary store can mint this.
enum HistoryKind { prose, memory }

final class HistoryScope {
  HistoryScope({
    required this.work,
    required this.first,
    required this.last,
    required this.until,
    required this.kind,
    this.read = false,
    this.share = false,
    Map<String, List<String>> aliases = const {},
  }) : aliases = Map.unmodifiable({
         for (final e in aliases.entries)
           e.key: List<String>.unmodifiable(e.value),
       }) {
    if (first < 1 ||
        last < first ||
        last - first >= 1000 ||
        until < first ||
        aliases.length > 16 ||
        aliases.entries.any(
          (e) => e.value.length > 8 || [e.key, ...e.value].any(_badTerm),
        )) {
      throw const FormatException('历史范围或已核别名无效');
    }
  }
  final String work;
  final int first, last, until;
  final HistoryKind kind;
  final bool read, share;
  final Map<String, List<String>> aliases;
  Json get _scope => {
    'work': work,
    'first': first,
    'last': last,
    'until': until,
    'kind': kind.name,
    'read': read,
    'share': share,
  };
}

bool _badTerm(String text) => text.trim().isEmpty || text.length > 128;

final class HistoryQuery {
  HistoryQuery(this.text, {this.subject, this.property, this.version}) {
    if ([text, ?subject, ?property, ?version].any(_badTerm)) {
      throw const FormatException('检索词无效');
    }
  }
  final String text;
  final String? subject, property, version;
}

enum HistoryStatus { denied, budget, noMatch, unavailable, ok }

/// Public locators contain neither quotes nor an identifier derived from
/// invisible material. Their indices are local to this particular page.
final class HistoryPage {
  HistoryPage._(
    this._store,
    this._request,
    this.status, {
    this.scanned = 0,
    this.more = false,
    this._authority = const {},
    this._pins = const [],
  });
  final SqliteLibrary _store;
  final AuthorRequest _request;
  final Json _authority;
  final List<Json> _pins;
  final HistoryStatus status;
  final int scanned;
  final bool more;
  bool _closed = false;
  void close() => _closed = true;
  List<Json> get locations => _pins.map(_location).toList();
  Json get view => {
    'status': status.name,
    'scanned': scanned,
    'more': more,
    'locations': locations,
    'coverage': '仅限获准范围，未读到不能证明不存在',
  };

  void _check() {
    if (_closed ||
        _store._closed ||
        _authority['read'] != true ||
        _store.revision != _request.data['revision'] ||
        _store._db.select('SELECT 1 FROM control_results WHERE request=?', [
          _request.id,
        ]).isNotEmpty ||
        digest(_store._basis(_request.work, _request.data['chapter'])) !=
            _authority['basis']) {
      throw _invalidDraft;
    }
  }

  HistorySelection select(List<int> indices) {
    _check();
    if (indices.isEmpty ||
        indices.length > _pins.length ||
        indices.toSet().length != indices.length ||
        indices.any((i) => i < 0 || i >= _pins.length)) {
      throw _invalidDraft;
    }
    final pins = [for (final i in indices) _pins[i]];
    if (pins.fold<int>(
          0,
          (n, p) => n + (p['end'] as int) - (p['start'] as int),
        ) >
        _authority['readUnits']) {
      throw _invalidDraft;
    }
    return HistorySelection._(this, {..._authority, 'pins': pins});
  }
}

Json _location(Json p) => {
  for (final k in ['chapter', 'version', 'start', 'end', 'source']) k: p[k],
};

/// Reading a preview does not create a citation in a run. The run must
/// independently read through its room and obtain a run-local reference.
final class HistorySelection {
  const HistorySelection._(this._page, this._ticket);
  final HistoryPage _page;
  final Json _ticket;
  List<Json> read() {
    _page._check();
    final db = _page._store, q = _page._request;
    final basis = db._basis(q.work, q.data['chapter']);
    final grants = db._historyPassages(
      q.work,
      {
        'basis': basis,
        'history': _ticket,
        'observer': q.data['observer'],
        'grants': _narrow(q.data['grants'] ?? [], q.data),
      },
      db._concealed(q.work, basis['number']),
      null,
    );
    return [
      for (final g in grants)
        {
          ..._location({...g.pin, 'source': g.source.name}),
          'quote': g.load()!,
        },
    ];
  }
}

String _requiredRight(Json scope) =>
    scope['kind'] == 'prose' ? 'read' : 'memory';

bool _permittedHistory(
  Json scope,
  String w,
  int n,
  String? observer,
  List rights,
) =>
    scope['work'] == w &&
    scope['until'] < n &&
    rights.contains(_requiredRight(scope)) &&
    (observer == null || scope['kind'] == 'memory');

typedef _HistorySource = ({
  int number,
  String id,
  String version,
  int units,
  String Function() load,
  Json? fact,
});

Json _pin(_HistorySource s, String text, int start, int end, String? viewer) =>
    {
      'chapter': s.number,
      'id': s.id,
      'version': s.version,
      'start': start,
      'end': end,
      'source': s.fact == null
          ? 'prose'
          : viewer == null
          ? 'memory'
          : 'fact',
      'digest': digest(text.substring(start, end)),
      if (s.fact case final Json fact)
        'origin': digest([
          fact['node'],
          fact['event'],
          fact['versionId'],
          fact['evidence'],
        ]),
    };

// Each start belongs to one block. The overlap contains a whole query even
// when it straddles a seam. Offsets always refer to the source, never a join.
Iterable<(int, int)> _windows(String text, Set<String> terms, bool fact) sync* {
  if (fact) {
    if (terms.any(text.contains)) yield (0, text.length);
    return;
  }
  for (var i = 0; i < text.length; i += 256) {
    final end = (i + 256 + 127).clamp(0, text.length);
    final block = text.substring(i, end);
    if (!terms.any((t) {
      final at = block.indexOf(t);
      return at >= 0 && at < 256;
    })) {
      continue;
    }
    var a = (i - 64).clamp(0, text.length), b = end;
    bool split(int k) =>
        k > 0 && k < text.length && text.codeUnitAt(k) >> 10 == 0x37;
    if (split(a)) a--;
    if (split(b)) b++;
    yield (a, b);
  }
}

typedef _Candidate = ({int score, Json pin});
int _compareHistory(_Candidate a, _Candidate b) {
  final byScore = b.score.compareTo(a.score);
  if (byScore != 0) return byScore;
  for (final k in ['chapter', 'id', 'version', 'start']) {
    final diff = (a.pin[k] as Comparable).compareTo(b.pin[k]);
    if (diff != 0) return diff;
  }
  return 0;
}

extension HistoryLookup on SqliteLibrary {
  // Visibility gates precede all public accounting. A single-chapter replay
  // still uses the effective state at the original cutoff, never at the hit.
  Iterable<_HistorySource> _historySources(
    String w,
    Json scope,
    String? observer,
    List<String> hidden, {
    int? only,
  }) sync* {
    final int first = scope['first'], until = scope['until'];
    final last = (scope['last'] as int).clamp(first, until);
    if (only != null && (only < first || only > last)) return;
    if (scope['kind'] == 'prose') {
      for (final row in _db.select(
        '''
        SELECT c.number,c.id,c.head,v.units FROM chapters c
        JOIN versions v ON v.work=c.work AND v.chapter=c.id AND v.id=c.head
        JOIN objects o ON o.hash=v.hash
        WHERE c.work=? AND c.number BETWEEN ? AND ? AND c.review=0 AND v.units>0
          AND NOT EXISTS (SELECT 1 FROM impact_reviews r WHERE r.work=c.work
            AND r.number=c.number AND r.decision IS NULL)
          AND NOT EXISTS (SELECT 1 FROM json_each(?) h WHERE instr(o.content,h.value)>0)
        ORDER BY c.number''',
        [w, only ?? first, only ?? last, jsonEncode(hidden)],
      )) {
        final String id = row['id'], v = row['head'];
        if (_blocked(hidden, [id, v])) continue;
        yield (
          number: row['number'] as int,
          id: id,
          version: v,
          units: row['units'] as int,
          fact: null,
          load: () => body(w, id, v),
        );
      }
      return;
    }
    if (_active(w, until) == null) return;
    for (final f in _visible(w, until, observer, hidden)) {
      final int n = f['number'];
      if (n < first ||
          n > last ||
          (only != null && only != n) ||
          _blocked(hidden, f) ||
          _active(w, n) != f['node'] ||
          _db.select(
            'SELECT 1 FROM chapters WHERE work=? AND number=? AND id=? AND head=? AND review=0',
            [w, n, f['chapterId'], f['versionId']],
          ).isEmpty) {
        continue;
      }
      final text = jsonEncode({
        for (final k in ['subject', 'property', 'value', 'observer']) k: f[k],
      });
      if (text.length > 4096 || _blocked(hidden, text)) continue;
      // The local fact key is independent of event order or private siblings.
      final version = "${f['versionId']}/${digest(text)}";
      if (_blocked(hidden, version)) continue;
      yield (
        number: n,
        id: f['chapterId'] as String,
        version: version,
        units: text.length,
        fact: f,
        load: () {
          ChapterEvidence.fromJson(
            f['evidence'],
          ).verify(body(w, f['chapterId'], f['versionId']));
          return text;
        },
      );
    }
  }

  HistoryPage locateHistory(
    AuthorRequest q,
    HistoryQuery query, {
    HistoryScope? scope,
    bool ranked = true,
    int scanUnits = 2100000,
    int returnUnits = 2048,
    int readUnits = 4096,
    int top = 5,
  }) {
    _labOnly();
    if (scanUnits < 1 ||
        scanUnits > 2100000 ||
        returnUnits < 1 ||
        returnUnits > 2048 ||
        readUnits < 1 ||
        readUnits > 4096 ||
        top < 1 ||
        top > 5) {
      throw const FormatException('检索预算无效');
    }
    final denied = HistoryPage._(this, q, HistoryStatus.denied);
    final w = q.work, j = q.data;
    if (scope == null ||
        q.op != 'start' ||
        scope.work != w ||
        _lab['enabled'] != 1 ||
        j['revision'] != revision ||
        _db.select('SELECT 1 FROM control_results WHERE request=?', [
          q.id,
        ]).isNotEmpty) {
      return denied;
    }
    final basis = _basis(w, j['chapter']);
    final int n = basis['number'];
    final String? observer = j['observer'];
    final rights = _narrow(j['grants'] ?? [], j);
    if (!_permittedHistory(scope._scope, w, n, observer, rights) ||
        _one('SELECT head FROM chapters WHERE work=? AND id=?', [
              w,
              j['chapter'],
            ])['head'] !=
            j['version']) {
      return denied;
    }
    final selection = Selection(
      w,
      j['chapter'],
      j['version'],
      body(w, j['chapter'], j['version']),
      j['start'],
      j['end'],
    );
    if (selection.end - selection.start > 4096) return denied;
    final hidden = {
      ..._concealed(w, n),
      ..._concealed(w, scope.until),
    }.toList();
    if (_blocked(hidden, [
      observer,
      selection.visible,
      j['text'],
      query.text,
      query.subject,
      query.property,
      query.version,
    ])) {
      return denied;
    }
    final aliases = (scope.aliases[query.subject] ?? const <String>[])
        .where((v) => !_blocked(hidden, v))
        .toList();
    final terms = {query.text, if (query.subject == query.text) ...aliases};
    final best = <_Candidate>[];
    var scanned = 0, budget = false, more = false;
    for (final s in _historySources(w, scope._scope, observer, hidden)) {
      if (scanned + s.units > scanUnits) {
        budget = true;
        break;
      }
      final text = s.load();
      if (s.units != text.length || _blocked(hidden, text)) throw _invalidDraft;
      scanned += s.units;
      for (final (a, b) in _windows(text, terms, s.fact != null)) {
        final clip = text.substring(a, b);
        bool match(String k, String? value) =>
            value != null &&
            (s.fact == null ? clip.contains(value) : s.fact![k] == value);
        final score = !ranked
            ? 0
            : (match('subject', query.subject) ? 16 : 0) +
                  (aliases.any((v) => match('subject', v)) ? 8 : 0) +
                  (match('property', query.property) ? 4 : 0) +
                  (query.version != null &&
                          (s.fact?['versionId'] ?? s.version) == query.version
                      ? 2
                      : 0) +
                  (clip.contains(query.text) ? 1 : 0);
        final candidate = (score: score, pin: _pin(s, text, a, b, observer));
        best.add(candidate);
        best.sort(_compareHistory);
        if (best.length > top) {
          best.removeLast();
          more = true;
        }
      }
    }
    final pins = <Json>[];
    var units = 2;
    for (final item in best) {
      units += jsonEncode(_location(item.pin)).length + (pins.isEmpty ? 0 : 1);
      if (units > returnUnits ||
          item.pin['end'] - item.pin['start'] > readUnits && scope.read) {
        budget = true;
        break;
      }
      pins.add(item.pin);
    }
    final status = budget
        ? HistoryStatus.budget
        : pins.isNotEmpty
        ? HistoryStatus.ok
        : scanned == 0
        ? HistoryStatus.unavailable
        : HistoryStatus.noMatch;
    return HistoryPage._(
      this,
      q,
      status,
      scanned: scanned,
      more: more || budget,
      authority: {
        ...scope._scope,
        'basis': digest(basis),
        'epoch': _lab['epoch'],
        'observer': observer,
        'readUnits': readUnits,
      },
      pins: pins,
    );
  }

  bool _historyCurrent(String w, Json c, List<String> hidden) {
    if (c['history'] == null) return true;
    try {
      _historyPassages(w, c, hidden, null);
      return true;
    } on LibraryFailure {
      return false;
    } on FormatException {
      return false;
    }
  }

  List<Passage> _historyPassages(
    String w,
    Json c,
    List<String> hidden,
    Map<(String, int, String), String>? ids,
  ) {
    final Json h = c['history'];
    final List rights = c['grants'];
    final String? observer = c['observer'];
    // A narrowed branch cannot fall back to the ordinary near-chapter room.
    if (!rights.contains(_requiredRight(h))) return [];
    if (!_permittedHistory(h, w, c['basis']['number'], observer, rights) ||
        h['read'] != true ||
        h['observer'] != observer ||
        h['basis'] != digest(c['basis']) ||
        h['epoch'] != _lab['epoch'] ||
        _lab['enabled'] != 1) {
      throw _invalidDraft;
    }
    final concealed = {...hidden, ..._concealed(w, h['until'])}.toList();
    final grants = <Passage>[];
    var units = 0;
    for (final Json p in h['pins']) {
      final s = _historySources(
        w,
        h,
        observer,
        concealed,
        only: p['chapter'],
      ).where((s) => s.id == p['id'] && s.version == p['version']).firstOrNull;
      if (s == null) throw _invalidDraft;
      final text = s.load();
      final int a = p['start'], b = p['end'];
      units += b - a;
      if (a < 0 ||
          b > text.length ||
          b <= a ||
          units > h['readUnits'] ||
          text.length != s.units ||
          _blocked(concealed, text) ||
          digest(_pin(s, text, a, b, observer)) != digest(p)) {
        throw _invalidDraft;
      }
      final source = Source.values.byName(p['source']);
      ids?[(source.name, s.number, s.version)] = s.id;
      grants.add(
        Passage(
          work: w,
          chapter: s.number,
          version: s.version,
          start: a,
          end: b,
          observer: observer,
          source: source,
          load: () => text.substring(a, b),
          transferable:
              source == Source.prose &&
              h['share'] == true &&
              rights.contains('share') &&
              rights.contains('delegate'),
          current: () =>
              !_closed &&
              digest(_basis(w, c['basis']['chapter'])) == h['basis'] &&
              _historyCurrent(w, c, _concealed(w, c['basis']['number'])),
        ),
      );
    }
    return grants;
  }
}
