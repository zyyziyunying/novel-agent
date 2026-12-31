part of 'bounded_context.dart';

/// The sequence belongs to the host, not to the message indices that are
/// renumbered when a new segment is encoded.
final class ContextEvent {
  ContextEvent(this.binding, this.sequence, Json raw, {this.protected = false})
    : _data = _clone(raw) {
    if (sequence < 1) throw const Denied('eventConflict');
    final d = _data['decision'];
    if (d == null) {
      final keys = _data.keys.toSet();
      final known =
          keys.length == 1 &&
              const {
                'author',
                'material',
                'followup',
                'conflict',
              }.contains(keys.single) ||
          keys.length == 2 &&
              keys.containsAll(['previousGoal', 'priorReport']) ||
          keys.containsAll(['deliverable', 'stop', 'material']) &&
              keys.difference({
                'deliverable',
                'stop',
                'material',
                'method',
              }).isEmpty;
      if (!known) throw const Denied('unknownEvent');
      return;
    }
    if (_data.keys.any((k) => k != 'decision' && k != 'observation')) {
      throw const Denied('unknownEvent');
    }
    final decision = Decision.parse(d);
    final o = _data['observation'];
    if (o == null) return; // Open action or question. Never eligible.
    if (o is! Json ||
        decision.kind != ActionKind.tool &&
            decision.kind != ActionKind.delegate) {
      throw const Denied('unknownEvent');
    }
    if (!const {
      Tool.search,
      Tool.read,
      Tool.knowledge,
    }.contains(decision.tool)) {
      return;
    }
    if (o.keys.any(
          (k) => !const {'scanned', 'matches', 'truncated', 'gap'}.contains(k),
        ) ||
        o['scanned'] is! List ||
        o['matches'] is! List ||
        o['truncated'] is! bool) {
      throw const Denied('unknownObservation');
    }
    final ranges = (o['scanned'] as List).cast<Json>();
    final matches = (o['matches'] as List).cast<Json>();
    final returned = ranges.where((r) => r['returned'] != 0).toList();
    if (returned.length != matches.length) throw const Denied('evidenceGap');
    for (final (i, hit) in matches.indexed) {
      final range = returned[i];
      final quote = hit['quote'];
      final pin = Map.of(hit)
        ..remove('quote')
        ..remove('ref');
      final fromScan = Map.of(range)
        ..remove('units')
        ..remove('returned')
        ..remove('digest');
      if (quote is! String ||
          quote.length != range['returned'] ||
          quote.length != range['end'] - range['start'] ||
          digest(quote) != range['digest'] ||
          digest(pin) != digest(fromScan)) {
        throw const Denied('evidenceGap');
      }
      if (!_refs.add(readText(hit['ref']))) {
        throw const Denied('invalidCitation');
      }
    }
    if (!protected && matches.isNotEmpty) {
      // The scan has the exact version, offsets, result kind, text digest,
      // hit/miss, truncation and gap. No quote, instructions or citation id.
      _locator = {
        'tool': decision.tool!.name,
        'scanned': ranges,
        'truncated': o['truncated'],
        'gap': ?o['gap'],
      };
    }
  }
  final ContextBinding binding;
  final int sequence;
  final bool protected;
  final Json _data;
  final _refs = <String>{};
  Json? _locator;
  late final String hash = digest([sequence, protected, _data]);
  late final String? _key = _locator == null ? null : digest(_locator!);
  bool get _complete => completeGroup(_data);
  bool _needed(ContextFrame frame) =>
      protected || _refs.any(frame._required.contains);
}

final class _Range {
  const _Range(this.first, this.last);
  final int first, last;
  bool intersects(ContextFrame frame) {
    for (var i = first - 1; i < last; i++) {
      if (frame._events[i]._needed(frame)) return true;
    }
    return false;
  }
}

bool _sameRanges(List<_Range> a, List<_Range> b) =>
    a.length == b.length &&
    a.indexed.every(
      (entry) =>
          entry.$2.first == b[entry.$1].first &&
          entry.$2.last == b[entry.$1].last,
    );

int _cutoff(List<ContextEvent> events) =>
    events.reversed.where((e) => e._complete).skip(2).firstOrNull?.sequence ??
    0;

Iterable<_Range> _candidates(ContextFrame frame) sync* {
  final events = frame._events;
  final cutoff = _cutoff(events);
  // Keep one actual occurrence even when all copies precede the recent tail.
  final last = {
    for (final e in events)
      if (e._key != null) e._key: e.sequence,
  };
  int i = 0;
  while (i < cutoff) {
    final first = events[i++];
    final key = first._key;
    if (key == null || first._needed(frame) || last[key] == i) continue;
    while (i < cutoff &&
        events[i]._key == key &&
        !events[i]._needed(frame) &&
        last[key] != i + 1) {
      i++;
    }
    yield _Range(first.sequence, i);
  }
}

List<Json> _project(ContextFrame frame, List<_Range> ranges) {
  final events = frame._events;
  final result = <Json>[];
  var cursor = 0;
  final cutoff = _cutoff(events);
  for (final r in ranges) {
    if (r.first <= cursor || r.last < r.first || r.last > cutoff) {
      throw const Denied('coverage');
    }
    while (cursor < r.first - 1) {
      result.add(events[cursor++]._data);
    }
    final original = events[cursor];
    while (cursor < r.last) {
      final e = events[cursor++];
      if (e._key == null || e._key != original._key || e._needed(frame)) {
        throw const Denied('coverage');
      }
    }
    result.add({
      'navigationOnly': {
        'rule': projectionRule,
        'first': r.first,
        'last': r.last,
        ...original._locator!,
      },
    });
  }
  while (cursor < events.length) {
    result.add(events[cursor++]._data);
  }
  return result;
}

// Only original observations and explicitly attributed reports supply refs.
// A locator is deliberately absent from this namespace.
Map<String, Json> _pins(List history) {
  final out = <String, Json>{};
  for (final event in history) {
    final o = event['observation'];
    if (o == null) continue;
    final report = o['report'];
    for (final Json pin in [
      if (o['ref'] != null) o,
      ...?o['matches'] as List?,
      ...?report?['evidence'] as List?,
      ...?report?['counterEvidence'] as List?,
    ]) {
      final ref = readText(pin['ref']);
      if (report != null && !ref.startsWith("${o['run']}/")) {
        throw const Denied('invalidReport');
      }
      if (out.containsKey(ref) && digest(pin) != digest(out[ref]!)) {
        throw const Denied('invalidCitation');
      }
      out[ref] = pin;
    }
  }
  return out;
}
