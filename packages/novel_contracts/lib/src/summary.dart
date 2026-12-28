import 'workspace.dart';
import 'v2/validation.dart';

/// Returned in dependency order; a chapter is always a saved text version.
class SummaryScope {
  SummaryScope._(Json j)
    : source = identifier(j['source']),
      kind = choice(j['kind'], {'chapter', 'range', 'volume', 'book'}),
      status = choice(j['status'], {'missing', 'stale', 'ready'}),
      rule = identifier(j['rule']),
      chapter = optionalIdentifier(j['chapter']),
      version = optionalIdentifier(j['version']),
      first = integer(j['first'], minimum: 1),
      last = integer(j['last'], minimum: 1),
      inputs = items(j['inputs'], identifier);
  final String source, kind, status, rule;
  final String? chapter, version;
  final int first, last;
  final List<String> inputs;
  bool get ready => status == 'ready';

  static Map<String, SummaryScope> parse(Json page) {
    final index = <String, SummaryScope>{};
    final used = <String>{};
    const bad = FormatException('摘要范围与输入版本不匹配');
    for (final j in items(
      page['nodes'],
      (v) => objectWithOptional(
        v,
        {'kind', 'first', 'last', 'inputs', 'status', 'source', 'rule'},
        {'chapter', 'version'},
      ),
    )) {
      final s = SummaryScope._(j);
      if (s.first > s.last ||
          index.containsKey(s.source) ||
          page['until'] != null &&
              s.last > integer(page['until'], minimum: 1)) {
        throw bad;
      }
      if (s.kind == 'chapter') {
        if (s.first != s.last ||
            s.chapter == null ||
            s.version == null ||
            s.inputs.isNotEmpty) {
          throw bad;
        }
      } else {
        if (s.chapter != null ||
            s.version != null ||
            s.inputs.isEmpty ||
            s.inputs.length > 10) {
          throw bad;
        }
        var previous = 0;
        for (final id in s.inputs) {
          final child = index[id];
          if (child == null ||
              !used.add(id) ||
              child.first <= previous ||
              child.kind == 'book' ||
              s.ready && !child.ready) {
            throw bad;
          }
          previous = child.last;
        }
        if (index[s.inputs.first]!.first != s.first || previous != s.last) {
          throw bad;
        }
      }
      index[s.source] = s;
    }
    final root = index.values.lastOrNull;
    if (page['root'] != root?.source ||
        root != null &&
            (root.kind != 'book' || used.length != index.length - 1)) {
      throw bad;
    }
    return Map.unmodifiable(index);
  }
}
