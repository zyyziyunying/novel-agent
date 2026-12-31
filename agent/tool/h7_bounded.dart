// Offline comparisons only. Use H7.1's fixed text, queries and actual wire
// digests. The unconstrained controls are never sent to a provider.
import 'dart:convert';
import 'dart:io';

import 'package:novel_agent/src/harness/bounded_context.dart';
import 'package:novel_agent/src/harness/context_wire.dart';
import 'package:novel_agent/src/harness/harness.dart';
import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_agent/src/harness/materials.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_agent/src/openai_responses.dart';
import 'package:novel_contracts/novel_contracts.dart';

import 'h7_baseline.dart' as base;

InputBudget budget(int limit, {int remaining = 20000000}) => InputBudget(
  single: limit,
  window: limit + 2560,
  output: 2048,
  margin: 512,
  remaining: remaining,
  reserved: 1024,
  finish: 2048,
);

ContextBinding binding({
  String run = 'offline',
  String revision = '1',
  int permission = 1,
  bool child = false,
  String methods = 'none',
}) => (
  run: run,
  work: base.work,
  branch: 'fixture',
  revision: revision,
  target: 1,
  permission: permission,
  model: OpenAiWriter.sol.id,
  methods: methods,
  rule: projectionRule,
  child: child,
);

/// Use the same filtered slices as the H7.1 fixture without touching any
/// library. Each unmarked control must match its archived SHA-256.
Future<({Json task, List<Json> events})> fixture(int count, int turns) async {
  final room = ReadingRoom(base.work, count, [
    for (var i = count - 1; i >= count - 8; i--)
      Passage(
        work: base.work,
        chapter: i,
        version: 'v$i',
        start: 0,
        end: 2000,
        load: () => base.chapter(i, count),
      ),
  ]);
  late Json task;
  final h = Harness(
    id: 'offline',
    workspace: 'fixture',
    revision: 1,
    goal: '核实船名，别把听说写成亲见。',
    target: 1,
    permission: 1,
    selection: Selection(
      base.work,
      'c$count',
      'v$count',
      base.chapter(count, count),
      0,
      8,
    ),
    allowed: [Tool.read, Tool.search],
    room: room,
    now: () => 0,
    deadline: 10000,
    newReference: () => throw StateError('no dispatch'),
    decide: (input) async {
      task = Map.of(input)
        ..remove('history')
        ..remove('remaining');
      return {'kind': 'stop', 'text': '只取初始投影'};
    },
  );
  await h.start();
  final events = <Json>[];
  for (var i = 1; i <= turns; i++) {
    final args = {'query': base.marker(i)};
    events.add({
      'decision': {'kind': 'tool', 'name': 'search', 'args': args},
      'observation': room.query(Tool.search, args, () => 'e$i', (_) {}),
    });
  }
  return (task: task, events: events);
}

Future<List<Json>> replay(
  int count,
  int turns, {
  required Breakpoints policy,
  required int cap,
  required bool compress,
}) async {
  final input = await fixture(count, turns);
  final scope = binding();
  final all = [
    for (final (i, e) in input.events.indexed) ContextEvent(scope, i + 1, e),
  ];
  final rows = <Json>[];
  final window = BoundedContext(
    policy: policy,
    compress: compress,
    onMeasure: rows.add,
  );
  var balance = 20000000;
  for (var i = 1; i <= turns; i++) {
    final remaining = {
      'tools': turns - i,
      'decisions': turns - i + 1,
      'readUnitsPerQuery': 4096,
      'time': 10000 - i,
    };
    final frame = ContextFrame(
      binding: scope,
      task: input.task,
      events: all.take(i),
      requiredRefs: {'e$i'},
      remaining: remaining,
      budget: budget(cap, remaining: balance),
    );
    var called = false;
    try {
      await window.decide(
        read: (_) => frame,
        verify: (ref, source) =>
            ref == 'e$i' &&
            source['quote'] == base.chapter(count - 1, count) &&
            source['version'] == 'v${count - 1}' &&
            source['chapter'] == count - 1,
        script: (view) async {
          called = true;
          final history = view['history'] as List;
          var cursor = 0;
          for (final e in history) {
            if (e['navigationOnly'] case final Json nav) {
              if (nav['first'] != cursor + 1 ||
                  nav['last'] > i - 2 ||
                  nav['rule'] != projectionRule) {
                throw StateError('覆盖序号不连续');
              }
              for (; cursor < nav['last']; cursor++) {
                final o = input.events[cursor]['observation'];
                if (digest(o['scanned']) != digest(nav['scanned']) ||
                    o['gap'] != nav['gap'] ||
                    o['truncated'] != nav['truncated']) {
                  throw StateError('定位或缺口丢失');
                }
              }
            } else {
              if (jsonEncode(e) != jsonEncode(input.events[cursor++])) {
                throw StateError('事件差异');
              }
            }
          }
          if (cursor != i || digest(view['remaining']) != digest(remaining)) {
            throw StateError('丢失事件或重置额度');
          }
          return {
            'kind': 'answer',
            'text': '已查到船号。',
            'refs': ['e$i'],
          };
        },
      );
    } on Denied catch (e) {
      if (e.reason != 'inputLimit' || called || !rows.last['stopped']) rethrow;
    }
    final row = rows.last;
    row.addAll({
      'chapters': count,
      'turns': turns,
      'policy': policy.name,
      'compression': compress,
      'simulated': called,
      'balanceBefore': balance,
    });
    if (!called) break;
    balance -= row['units'] as int;
  }
  return rows;
}

Future<void> main(List<String> args) async {
  if (args.length == 1 && args.single == '--template') {
    // Public synthetic header only. The verifier reconstructs every event,
    // dynamic tail and explicit marker independently from this header.
    final seed = await fixture(100, 0);
    stdout.writeln(
      jsonEncode(
        base.wire({
          ...seed.task,
          'history': [],
          'remaining': <String, dynamic>{},
        }),
      ),
    );
    return;
  }
  if (args.isNotEmpty) throw const FormatException('仅支持离线回放或 --template');
  final original = File('docs/research/runs/2026-12-31-h71/rounds.jsonl')
      .readAsLinesSync()
      .map((s) => jsonDecode(s) as Json)
      .where((r) => r['sample'] == 0);
  final frozen = {
    for (final r in original)
      (r['chapters'], r['turns'], r['turn']): r['sha256'],
  };
  for (final (n, t) in [
    (100, 5),
    (100, 20),
    (100, 80),
    (500, 20),
    (1000, 20),
    (1000, 80),
  ]) {
    for (final (policy, cap, compress) in [
      for (final policy in Breakpoints.values) (policy, 1000000, false),
      for (final cap in [8192, 16384, 32768])
        for (final enabled in [false, true]) (Breakpoints.spaced, cap, enabled),
    ]) {
      for (var sample = 0; sample < 3; sample++) {
        final rows = await replay(
          n,
          t,
          policy: policy,
          cap: cap,
          compress: compress,
        );
        for (final r in rows) {
          if (!compress && frozen[(n, t, r['cursor'])] != r['unmarkedSha256']) {
            throw StateError('H7.1 报文不匹配');
          }
          stdout.writeln(jsonEncode({'sample': sample, ...r}));
        }
      }
    }
  }
}
