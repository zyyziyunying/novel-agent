part of 'evidence_window.dart';

String _sourceKey(Json pin) => digest([
  for (final field in [
    'source',
    'chapter',
    'version',
    'start',
    'end',
    'observer',
  ])
    pin[field],
]);

// An existing receipt cannot lift a chapter cutoff or switch from an
// observer's facts to unrestricted prose.
void _checkScope(Json task, Json pin) {
  final Json scope = task['scope'];
  final n = integer(pin['chapter'], minimum: 1);
  final length = integer(pin['end']) - integer(pin['start']);
  readText(pin['version']);
  final allowed = switch (pin['source']) {
    'prose' =>
      scope['kind'] == 'prose' &&
          task['observer'] == null &&
          pin['observer'] == null,
    'fact' =>
      scope['kind'] == 'memory' &&
          task['observer'] != null &&
          pin['observer'] == task['observer'],
    'memory' =>
      scope['kind'] == 'memory' &&
          task['observer'] == null &&
          pin['observer'] == null,
    _ => false,
  };
  if (!allowed ||
      n < scope['first'] ||
      n > scope['last'] ||
      n > scope['until'] ||
      n > task['until'] ||
      length <= 0 ||
      pin.containsKey('quote') &&
          (pin['quote'] is! String || pin['quote'].length != length)) {
    throw const Denied('visibility');
  }
}

Iterable<Json> _hits(Json raw) sync* {
  final o = raw['observation'];
  if (o == null) return;
  if (o['ref'] != null) yield o;
  yield* List<Json>.from(o['matches'] ?? []);
  for (final key in ['evidence', 'counterEvidence']) {
    yield* List<Json>.from(o['report']?[key] ?? []);
  }
}

final class _Entry {
  _Entry(ContextBinding binding, this.seq, this.raw, this.protect) {
    // Validate against the original event grammar, including digest, quote
    // length and scanned range. Projected summaries cannot be appended.
    ContextEvent(binding, seq, raw, protected: protect);
    if (raw['observation']?['report'] != null) readText(report);
  }
  final int seq;
  final Json raw;
  final bool protect;
  bool get closed => completeGroup(raw);
  String? get tool => raw['decision']?['name'];
  bool get query => tool == 'search' || tool == 'knowledge';
  String? get report => raw['observation']?['report'] == null
      ? null
      : raw['observation']['run'] as String?;
  late final List<Json> hits = _hits(raw).toList();
  late final List<Json> locations = List<Json>.from(
    raw['observation']?['scanned'] ?? [],
  );
  bool get singleRead =>
      closed && (query || tool == 'read') && hits.length == 1;

  late final List<Json> sources = [
    for (final hit in hits)
      {
        ...(Map.of(hit)
          ..remove('quote')
          ..remove('text')),
        'sequence': seq,
        'owner': ?report,
        'digest': digest(hit['quote'] ?? hit['text'] ?? hit),
      },
  ];
  late final String? key = singleRead ? _sourceKey(hits.single) : null;

  bool eligible(Map<String, Json> uses) {
    if (!closed || protect) return false;
    if (report != null) return uses.containsKey(report);
    final o = raw['observation'];
    if (o['truncated'] != false || locations.any((s) => s['missing'] == true)) {
      return false;
    }
    if (singleRead) return locations.length == 1 && o['gap'] == null;
    if (!query || hits.isNotEmpty) return false;
    final gap = o['gap'];
    // Unknown and partial scans remain explicit instead of being described
    // as definite misses. Old location pages never grant a second read.
    return locations.isEmpty &&
            (gap == '仅覆盖已读范围，未读到不能证明不存在' ||
                gap == 'noMatch。仅定位，未回读。未匹配不等于不存在。') ||
        locations.isNotEmpty && gap == 'ok。仅定位，未回读。未匹配不等于不存在。';
  }

  // Compact tuples are descriptions, not action arguments or refs.
  // The caller knows the immutable scope from the task header.
  List<Object> describe(Map<String, Json> uses) {
    if (report != null) {
      final use = uses[report]!;
      return [
        'report',
        1,
        report!,
        use['adopt'],
        use['reason'],
        digest(raw['observation']['report']),
      ];
    }
    if (singleRead) {
      final h = hits.single;
      return [
        'read',
        1,
        h['chapter'],
        h['version'],
        h['start'],
        h['end'],
        h['source'],
      ];
    }
    final String gap = raw['observation']['gap'];
    if (gap.startsWith('ok。')) return ['located', 1, tool!, locations.length];
    return ['missing', 1, tool!, gap, raw['decision']['args']['query']];
  }
}

List<Json> _history(
  List<_Entry> items,
  Set<int> hidden,
  Map<int, Json> active,
  Map<String, Json> uses,
) {
  final out = <Json>[];
  var i = 0;
  while (i < items.length) {
    final first = items[i].seq;
    if (!hidden.contains(first)) {
      out.add(active[first] ?? items[i].raw);
      i++;
      continue;
    }
    final entries = <List<Object>>[];
    String? previous;
    while (i < items.length && hidden.contains(items[i].seq)) {
      final e = items[i++];
      final row = e.describe(uses);
      final group = switch (row.first) {
        'read' => e.key,
        'located' => 'page/${e.tool}/${e.locations.length}',
        _ => null,
      };
      if (group != null && group == previous) {
        entries.last[1] = (entries.last[1] as int) + 1;
      } else {
        entries.add(row);
      }
      previous = group;
    }
    out.add({
      'navigationOnly': {
        'rule': evidenceRule,
        'first': first,
        'last': i,
        'entries': entries,
      },
    });
  }
  return out;
}

typedef _Projection = ({
  Json view,
  List<Json> history,
  Set<int> hidden,
  ContextWire wire,
  int before,
});

_Projection _project(
  List<_Entry> items,
  Json task,
  Json tail,
  bool child,
  int limit,
  Set<int> hidden,
  Map<int, Json> active,
  Map<String, Json> uses,
  Set<int> keep,
) {
  _Projection build(Set<int> mask, [int? before]) {
    final history = _history(items, mask, active, uses);
    final view = <String, dynamic>{
      ...task,
      'history': history,
      'remaining': tail,
    };
    final wire = ContextWire.build(view, Breakpoints.spaced, child: child);
    return (
      view: view,
      history: history,
      hidden: mask,
      wire: wire,
      before: before ?? wire.units,
    );
  }

  final prior = build(hidden);
  if (prior.before * 5 < limit * 4) return prior;
  // Keep the first observation with evidence, the latest two closed actions
  // and the latest occurrence of each of three distinct source locations.
  // No expected citations, future probes or topic words enter the policy.
  final first = items.where((e) => e.singleRead).firstOrNull;
  if (first != null) keep.add(first.seq);
  final recent = <String>{};
  var closed = 0;
  for (final e in items.reversed) {
    if (e.closed && ++closed <= 2) keep.add(e.seq);
    if (recent.length < 3 && e.key != null && recent.add(e.key!)) {
      keep.add(e.seq);
    }
  }
  final next = {...hidden};
  // Fold whole contiguous eligible blocks oldest first; a range is always
  // reconstructed from the original sequence, never from prior navigation.
  var best = prior;
  for (var i = 0; i < items.length; i++) {
    final e = items[i];
    if (hidden.contains(e.seq) || keep.contains(e.seq) || !e.eligible(uses)) {
      continue;
    }
    next.add(e.seq);
    while (i + 1 < items.length &&
        !keep.contains(items[i + 1].seq) &&
        items[i + 1].eligible(uses)) {
      next.add(items[++i].seq);
    }
    final candidate = build({...next}, prior.before);
    if (candidate.wire.units < best.wire.units) best = candidate;
    if (best.wire.units * 5 <= limit * 3) break;
  }
  return best;
}
