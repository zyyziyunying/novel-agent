// Offline only. Capture two independent runs of the same public actors.
// No prompts, identifiers, timing noise or blind mappings in the report.
import 'dart:convert';
import 'dart:io';

import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_agent/src/openai_context.dart';
import 'package:novel_agent/src/openai_decision.dart';
import 'package:novel_agent/src/openai_responses.dart';
import 'package:novel_contracts/novel_contracts.dart';

import 'openai_l1.dart' as l1;

void _check(bool ok, String message) {
  if (!ok) throw StateError(message);
}

int _bytes(Object data) => utf8.encode(jsonEncode(data)).length;

bool _prefix(List old, List current) =>
    current.length >= old.length &&
    jsonEncode(old) == jsonEncode(current.take(old.length).toList());

/// Compare a single local session only. Never pool unrelated readers or roots.
Json compareTrace(List<Json> snapshots, List<Json> events) {
  _check(snapshots.isNotEmpty && snapshots.length == events.length, '轨迹长度不一致');
  var oldPrefix = 0, stable = 0, oldBytes = 0, newBytes = 0;
  for (final (i, old) in snapshots.indexed) {
    final candidate = events[i];
    final x = simulationProjection(old);
    final y = simulationProjection(candidate);
    _check(digest(x) == digest(y), '任务、授权、观察或额度不一致');
    final a = old['input'] as List, b = candidate['input'] as List;
    _check(
      a.length == 2 &&
          b.length == 3 + (x['history'] as List).length &&
          jsonEncode(a.first) == jsonEncode(b.first) &&
          jsonEncode(Map.of(old)..remove('input')) ==
              jsonEncode(Map.of(candidate)..remove('input')),
      '提示、模型或动作结构不一致',
    );
    oldBytes += _bytes(old);
    newBytes += _bytes(candidate);
    if (i == 0) continue;
    final prev = snapshots[i - 1], before = events[i - 1]['input'] as List;
    final prevHistory = simulationProjection(prev)['history'] as List;
    _check(
      _prefix(prevHistory, x['history']) &&
          jsonEncode(prev['text']) == jsonEncode(old['text']),
      '历史回退或授权变化，停止同轨比较',
    );
    if (_prefix(prev['input'], a)) oldPrefix++;
    if (_prefix(before.sublist(0, before.length - 1), b)) stable++;
  }
  _check(stable == events.length - 1, '任务或已发生事件的消息边界变化');
  return {
    'decisions': events.length,
    'adjacent': events.length - 1,
    'oldThroughHistory': oldPrefix,
    'newThroughHistory': stable,
    'snapshotRequestBytes': oldBytes,
    'eventsRequestBytes': newBytes,
  };
}

typedef _Trace = Map<(String, String, String), List<Json>>;

Future<({Json report, _Trace traces})> _capture(
  Directory base,
  ContextLayout layout,
) async {
  final dir = base.createTempSync('pair-');
  final r = await l1.rehearsePair(dir, layout: layout);
  _check(
    r['mock'] == true && r['complete'] == true && r['heldMicroUsd'] == 0,
    '演练未完成',
  );
  final record = jsonDecode(
    File('${dir.path}/${r['batch']}.json').readAsStringSync(),
  );
  final data = record['data'] as Json;
  _check(
    digest(data) == record['hash'] && digest(data['plan']) == r['manifest'],
    '演练快照不一致',
  );
  final plan = Map<String, dynamic>.of(data['plan']);
  final expected = l1.pairPlan(rehearsal: true);
  if (layout == ContextLayout.events) expected['template'] = eventTemplate;
  _check(digest(plan) == digest(expected), '模板以外的清单变动');
  final counts = <String, Json>{};
  final traces = <(String, String, String), List<Json>>{};
  for (final Json row in data['attempts']) {
    final body = row['body'] as Json;
    final String key = row['key'];
    if (row['kind'] == 'count') {
      _check(!counts.containsKey(key), '重复计数');
      counts[key] = row;
      continue;
    }
    final c = counts.remove(key)!;
    _check(
      c['run'] == row['run'] &&
          c['root'] == row['root'] &&
          jsonEncode(
                generationBody(c['body'], data['plan']['outputPerCall']),
              ) ==
              jsonEncode(body),
      '计数与生成报文不一致',
    );
    final id = (
      row['root'] as String,
      row['model'] as String,
      row['run'] as String,
    );
    (traces[id] ??= []).add(body);
  }
  _check(counts.isEmpty, '计数未配对');
  return (report: r, traces: traces);
}

// Stress the encoder with synthetic completed events only. This does not
// allocate more decision/tool quota or send requests for the extra entries.
Json historyProbe(Json first, int length) {
  final projection = simulationProjection(first);
  final writer = OpenAiWriter.values.singleWhere((m) => m.id == first['model']);
  final history = <Json>[];
  final old = <Json>[], fresh = <Json>[];
  for (var i = 0; i <= length; i++) {
    final view = <String, dynamic>{
      ...projection,
      'history': history,
      'remaining': {
        ...projection['remaining'] as Json,
        'decisions': length + 1 - i,
      },
    };
    Json input(ContextLayout layout) =>
        decisionInput(writer, view, child: false, pair: true, layout: layout);
    old.add(input(ContextLayout.snapshot));
    fresh.add(input(ContextLayout.events));
    history.add({
      'decision': {
        'kind': 'tool',
        'name': 'selection',
        'args': <String, dynamic>{},
      },
      'observation': {...projection['selection'] as Json, 'ref': 'e${i + 1}'},
    });
  }
  return compareTrace(old, fresh);
}

Future<Json> comparePublic(Directory base) async {
  final old = await _capture(base, ContextLayout.snapshot);
  final fresh = await _capture(base, ContextLayout.events);
  _check(
    old.traces.length == fresh.traces.length &&
        old.report['manifest'] != fresh.report['manifest'],
    '会话或模板清单不正确',
  );
  List normalized(Json r) => [
    for (final Json o in r['outcomes'])
      Map.of(o)
        ..remove('firstResultMs')
        ..remove('totalMs'),
  ];
  _check(
    digest(normalized(old.report)) == digest(normalized(fresh.report)) &&
        digest(old.report['assessment']) == digest(fresh.report['assessment']),
    '回答、报告、来源或取舍不一致',
  );
  // Compare successful decisions in each run's own order. Concurrent
  // readers may interleave differently, including at the final decision.
  Json actions(Json r) {
    final byRun = <String, List<Json>>{};
    for (final Json row in r['attempts']) {
      if (row['kind'] == 'generate') {
        final key = jsonEncode([row['root'], row['model'], row['run']]);
        (byRun[key] ??= []).add(row['decision'] as Json);
      }
    }
    return byRun;
  }

  _check(digest(actions(old.report)) == digest(actions(fresh.report)), '动作不一致');
  final results = <Json>[];
  for (final entry in old.traces.entries) {
    final (root, _, run) = entry.key;
    final outcome = (old.report['outcomes'] as List).singleWhere(
      (o) => root.startsWith("${o['case']}/"),
    );
    final index = (outcome['readers'] as List).indexWhere(
      (j) => j['run'] == run,
    );
    _check(run == 'leader' || index >= 0, '运行号归属不明');
    results.add({
      'group': root.split('/').first,
      'role': run == 'leader' ? 'leader' : 'reader-${index + 1}',
      ...compareTrace(entry.value, fresh.traces[entry.key]!),
    });
  }
  final first = old.traces.values.first.first;
  return {
    'mode': 'public-rehearsal',
    'snapshotManifest': old.report['manifest'],
    'eventsManifest': fresh.report['manifest'],
    'sessions': results,
    'historyProbes': {
      for (final n in [1, 2, 5, 10]) '$n': historyProbe(first, n),
    },
    'semanticMatch': true,
  };
}

Future<void> main(List<String> args) async {
  if (args.isNotEmpty) {
    stderr.writeln('仅允许无参数的公开离线对照');
    exitCode = 64;
    return;
  }
  final local = Directory('.local').absolute..createSync();
  final report = await comparePublic(local.createTempSync('context-lab-'));
  stdout.writeln(const JsonEncoder.withIndent('  ').convert(report));
}
