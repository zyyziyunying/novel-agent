// Local, post-review accounting for the Sol paired trial. Receives the
// integrity-checked _Book.read result; never sees prompts or headers.
import 'package:novel_contracts/novel_contracts.dart';

import 'package:novel_agent/src/harness/protocol.dart' show digest;
import 'package:novel_agent/src/openai_responses.dart';

void _requireMetric(bool ok) {
  if (!ok) throw const FormatException('回执与双初读清单不一致');
}

final class _Counters {
  int requests = 0,
      known = 0,
      hits = 0,
      input = 0,
      read = 0,
      writes = 0,
      output = 0,
      reasoning = 0,
      micro = 0,
      held = 0,
      errors = 0;
  bool writesKnown = true;
  int? countMs = 0, generationMs = 0;

  void add(Json row) {
    if (row['kind'] == 'count') {
      countMs = _sumTime(countMs, row);
      return;
    }
    generationMs = _sumTime(generationMs, row);
    requests++;
    if (row['state'] != 'ok') errors++;
    final u = row['usage'];
    if (u == null) {
      held += row['reserve'] as int;
      return;
    }
    known++;
    micro += u['microUsd'] as int;
    input += u['input'] as int;
    read += u['cached'] as int;
    if (u['cached'] > 0) hits++;
    output += u['output'] as int;
    reasoning += u['reasoning'] as int;
    if (u['writes'] == null) {
      writesKnown = false;
    } else {
      writes += u['writes'] as int;
    }
  }

  static int? _sumTime(int? prev, Json row) {
    if (prev == null || row['elapsedMs'] == null) return null;
    return prev + (row['elapsedMs'] as int);
  }

  Json get json {
    final exact = known > 0 && writesKnown;
    final ordinary = input - read - writes;
    const m = OpenAiWriter.sol;
    return {
      'calls': requests,
      'metered': known,
      'failures': errors,
      'heldMicroUsd': held,
      'input': known > 0 ? input : null,
      'output': known > 0 ? output : null,
      'reasoning': known > 0 ? reasoning : null,
      'cachedRequests': known > 0 ? hits : null,
      'cacheRead': known > 0 ? read : null,
      'cacheWrite': exact ? writes : null,
      'ordinary': exact ? ordinary : null,
      'inputTenthMicroUsd': exact
          ? ordinary * m.input + read * m.read + writes * m.write
          : null,
      'netSavingTenthMicroUsd': exact
          ? read * (m.input - m.read) - writes * (m.write - m.input)
          : null,
      'totalMicroUsd': micro,
      'countMs': countMs,
      'generateMs': generationMs,
    };
  }
}

final class _Series {
  final initial = _Counters(), followups = _Counters(), all = _Counters();
  final _runs = <String>{};
  void add(Json row) {
    all.add(row);
    final run = row['run'] as String;
    (_runs.contains(run) ? followups : initial).add(row);
    if (row['kind'] == 'generate') _runs.add(run);
  }

  Json get json => {
    'initial': initial.requests == 0 ? null : initial.json,
    'followups': followups.requests == 0 ? null : followups.json,
    'all': all.json,
  };
}

/// One report per batch. The order of count/generate responses may differ
/// across runs. Pair by key, attribute to reader creation order, not arrival.
Json pairUsageSummary(Json report) {
  final attempts = (report['attempts'] as List).cast<Json>();
  final outcomes = (report['outcomes'] as List).cast<Json>();
  const cases = ['D/pair', 'C/pair'];
  final groups = <String, Json>{};
  var total = 0, held = 0;
  final seen = <String>{};
  _requireMetric(
    report['counts'] == attempts.where((r) => r['kind'] == 'count').length &&
        report['generations'] ==
            attempts.where((r) => r['kind'] == 'generate').length,
  );
  _requireMetric(
    attempts.every((r) => cases.any((id) => r['root'] == '$id/sol')) &&
        outcomes.length <= 2 &&
        outcomes.indexed.every((e) => e.$2['case'] == cases[e.$1]),
  );
  for (final (index, id) in cases.indexed) {
    final outcome = outcomes.elementAtOrNull(index);
    final combined = _Series();
    final labels = <String, String>{'leader': 'leader'};
    for (final reader in outcome?['readers'] ?? []) {
      labels[reader['run']] = 'fresh-${labels.length}';
    }
    final sessions = <String, _Series>{};
    final counted = <String, Json>{};
    for (final row in attempts.where((r) => r['root'] == '$id/sol')) {
      _requireMetric(row['model'] == OpenAiWriter.sol.id);
      final key = row['key'] as String;
      if (row['kind'] == 'count') {
        _requireMetric(seen.add(key) && row['reserve'] == 0);
        counted[key] = row;
      } else {
        final prior = counted.remove(key);
        _requireMetric(
          row['kind'] == 'generate' &&
              prior != null &&
              prior['state'] == 'ok' &&
              prior['run'] == row['run'],
        );
        if (row['usage'] != null) {
          final u = OpenAiWriter.sol.meter(
            row['reported'],
            prior!['inputTokens'],
            report['outputPerCall'],
          );
          _requireMetric(digest(u) == digest(row['usage']));
        }
      }
      final label = labels.putIfAbsent(
        row['run'],
        () => 'unmapped-${labels.length}',
      );
      (sessions[label] ??= _Series()).add(row);
      combined.add(row);
    }
    _requireMetric(report['complete'] != true || counted.isEmpty);
    total += combined.all.micro;
    held += combined.all.held;
    groups[id] = {
      'wallMs': outcome?['totalMs'],
      'firstResultMs': outcome?['firstResultMs'],
      'combined': combined.json,
      'sessions': sessions.map((k, v) => MapEntry(k, v.json)),
    };
  }
  _requireMetric(
    total == report['knownMicroUsd'] && held == report['heldMicroUsd'],
  );
  return {
    'batch': report['batch'],
    'template': report['template'],
    'model': OpenAiWriter.sol.id,
    'outputCap': report['outputPerCall'],
    'mock': report['mock'],
    'manifest': report['manifest'],
    'complete': report['complete'],
    'counts': report['counts'],
    'generations': report['generations'],
    'knownMicroUsd': total,
    'heldMicroUsd': held,
    'groups': groups,
  };
}

// Post-unblinding only. The first generation in each isolated reader is
// its own initial request. Do not combine fixed probes with free decisions.
Json cacheUsageSummary(List<Json> rows, List<Json> tasks, List outcomes) {
  final summaries = <String, Json>{};
  for (final (i, t) in tasks.indexed) {
    final outcome = outcomes.elementAtOrNull(i);
    final runs = <String, _Series>{};
    final verdicts = <String, int>{};
    final connections = <String, Json>{};
    final all = _Series();
    for (final r in rows.where((r) => r['root'] == t['id'])) {
      all.add(r);
      if (r['cacheVerdict'] case final String verdict) {
        verdicts[verdict] = (verdicts[verdict] ?? 0) + 1;
      }
      (runs[r['run']] ??= _Series()).add(r);
      if (t['delegate'] == true && r['transport']?['link'] is String) {
        final trace = r['transport'];
        final marks = trace['atMs'];
        final stats = connections[r['run']] ??= <String, dynamic>{
          'first': 0,
          'same': 0,
          'changed': 0,
          'unknown': 0,
          'openingMs': 0,
          'peerClose': 0,
        };
        stats[trace['link']]++;
        stats['openingMs'] += marks['writing'] - marks['opening'];
        if (trace['peerPersistent'] == false) stats['peerClose']++;
      }
    }
    summaries[t['arm']] = {
      'wallMs': outcome?['totalMs'],
      'firstResultMs': outcome?['firstResultMs'],
      if (verdicts.isNotEmpty) 'cacheVerdicts': verdicts,
      if (connections.isNotEmpty) 'connectionsByRun': connections,
      'combined': all.json,
      'sessions': runs.map((id, s) => MapEntry(id, s.json)),
    };
  }
  return summaries;
}
