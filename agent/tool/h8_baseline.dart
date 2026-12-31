// H8.1 offline only. No provider, executable model output or library path.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_agent/src/harness/bounded_context.dart';
import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';

import 'h7_bounded.dart' as h7;
import 'h8_evidence.dart';

// Scripted decisions see only the projected events. Navigation records and
// the expected source list are deliberately unavailable as evidence.
Json _answer(Json view) {
  String? name, claim, statement;
  for (final e in view['history']) {
    for (final hit in e['observation']?['matches'] ?? []) {
      final String text = hit['quote'];
      if (text.contains('陈默这个名字，林舟只听船夫提过。')) name = hit['ref'];
      final quote = RegExp('安九(?:改口)?说，[^。]+。').firstMatch(text);
      if (quote != null) {
        claim = hit['ref'];
        statement = quote[0];
      }
    }
  }
  if (name == null) return {'kind': 'ask', 'text': '已读范围缺少证词。'};
  return {
    'kind': 'answer',
    'text': '林舟只听船夫提过陈默的名字。${statement ?? ''}',
    'refs': [name, ?claim],
  };
}

// Test-side oracle. Check each projected event against the uncut tape,
// including the sequence covered by a navigation-only record.
Json grade(Trail trail, int cursor, Json remaining, Json view) {
  final task = Map.of(view)
    ..remove('history')
    ..remove('remaining');
  require(
    digest(task) == digest(trail.task) &&
        digest(view['remaining']) == digest(remaining),
    'task or allowance changed',
  );
  final turn = trail.turns[cursor - 1];
  final refs = <String>{};
  var seen = 0;
  for (final Json item in view['history']) {
    if (item['navigationOnly'] case final Json nav) {
      require(
        nav['first'] == seen + 1 &&
            nav['last'] >= nav['first'] &&
            nav['last'] <= cursor - 2 &&
            nav['rule'] == projectionRule,
        'invalid navigation',
      );
      while (seen < nav['last']) {
        final raw = trail.turns[seen++].event;
        final o = raw['observation'];
        require(
          raw['decision']['name'] == nav['tool'] &&
              o['matches'].isNotEmpty &&
              o['gap'] == nav['gap'] &&
              o['truncated'] == nav['truncated'] &&
              digest(o['scanned']) == digest(nav['scanned']),
          'lost coverage',
        );
      }
    } else {
      require(
        seen < cursor && digest(item) == digest(trail.turns[seen++].event),
        'event changed',
      );
      for (final Json hit in item['observation']['matches']) {
        final String ref = hit['ref'];
        require(refs.add(ref) && trail.verify(ref, hit), 'wrong source');
      }
    }
  }
  require(
    seen == cursor &&
        refs.containsAll(turn.required) &&
        turn.required.containsAll(turn.citations),
    'missing citation',
  );
  final actual = _answer(view);
  require(
    actual['text'] == turn.answer &&
        digest(actual['refs'] ?? []) == digest(turn.citations),
    'unsupported claim',
  );
  return actual;
}

Future<Json> replay(
  Trail trail, {
  required int turns,
  required int cap,
  required bool compress,
}) async {
  final binding = h7.binding(revision: digest(trail.task));
  final events = <ContextEvent>[], frames = <List<int>>[], proofs = <Json>[];
  var balance = 20000000, calls = 0, peak = 0;
  Json? last;
  final window = BoundedContext(
    compress: compress,
    onMeasure: (row) => last = row,
  );
  for (var i = 1; i <= turns; i++) {
    final turn = trail.turns[i - 1];
    events.add(ContextEvent(binding, i, turn.event));
    final remaining = <String, dynamic>{
      'tools': turns - i,
      'decisions': turns - i + 1,
      'readUnitsPerQuery': 4096,
      'time': 10000 - i,
    };
    final frame = ContextFrame(
      binding: binding,
      task: trail.task,
      events: events,
      remaining: remaining,
      budget: h7.budget(cap, remaining: balance),
      requiredRefs: turn.required,
    );
    final check = Stopwatch();
    Json? answer;
    last = null;
    try {
      answer = await window.decide(
        read: (_) => frame,
        verify: (ref, pin) {
          check.start();
          final valid = turn.required.contains(ref) && trail.verify(ref, pin);
          check.stop();
          return valid;
        },
        permits: (value) => !jsonEncode(value).contains('未采用的密信'),
        script: (view) async {
          calls++;
          check.start();
          final proposed = grade(trail, i, remaining, view);
          check.stop();
          return proposed;
        },
      );
    } on Denied catch (error) {
      if (error.reason != 'inputLimit' ||
          last?['stopped'] != true ||
          calls != i - 1) {
        rethrow;
      }
    }
    final row = last!;
    final int units = row['units'];
    require(
      row['cursor'] == i &&
          row['limit'] == cap &&
          row['requiredCount'] == turn.required.length &&
          row['lostRefs'].isEmpty &&
          row['stopped'] == (units > cap) &&
          (answer == null) == (units > cap),
      'unsafe result',
    );
    final List hits = turn.event['observation']['matches'];
    frames.add([
      units,
      row['bytes'],
      row['requiredCount'],
      row['segment'],
      turn.scanned,
      if (hits.isEmpty) 0 else hits.single['quote'].length,
      row['buildUs'],
      check.elapsedMicroseconds,
    ]);
    proofs.add({
      'wire': row['wireSha256'],
      'required': turn.required.toList(),
      'ranges': row['ranges'],
      'response': answer,
    });
    if (answer == null) break;
    peak = max(peak, units);
    balance -= units;
  }
  require(
    calls == turns || calls + 1 == frames.length && last!['stopped'],
    'missing frame',
  );
  final refused = calls < turns;
  return {
    'result': refused
        ? 'inputLimit'
        : proofs.last['response']['kind'] == 'ask'
        ? 'gap'
        : 'complete',
    'delivered': calls,
    'peak': peak,
    'total': 20000000 - balance,
    'proof': digest(proofs),
    'last': proofs.last,
    'frames': frames,
  };
}

Future<void> matrix(Json plan, String policy) async {
  require(plan['rule'] == projectionRule, 'unexpected rule');
  for (final int n in plan['chapters']) {
    for (final String profile in plan['profiles']) {
      late Database sql;
      final db = AuthorSite.create().open(onOpen: (d) => sql = d);
      try {
        prepare(sql, plan, n, profile);
        for (var sample = 0; sample < plan['samples']; sample++) {
          final group = {'chapters': n, 'profile': profile, 'sample': sample};
          final probes = collect(db, plan, n, profile);
          final lanes = {
            for (final String lane in plan['lanes'])
              lane: Trail(
                plan,
                n,
                probes,
                split: lane == 'split',
                policy: policy,
              ),
          };
          stdout.writeln(
            jsonEncode({
              ...group,
              'probes': [
                for (final p in probes) [p.scan, p.locateUs, p.readUs],
              ],
              'sources': digest([
                for (final p in probes) [p.query, p.hit],
              ]),
            }),
          );
          for (final int turns in plan['turns']) {
            for (final int cap in plan['caps']) {
              for (final compress in [false, true]) {
                stdout.writeln(
                  jsonEncode({
                    ...group,
                    'turns': turns,
                    'cap': cap,
                    'compress': compress,
                    for (final e in lanes.entries)
                      e.key: await replay(
                        e.value,
                        turns: turns,
                        cap: cap,
                        compress: compress,
                      ),
                  }),
                );
              }
            }
          }
        }
      } finally {
        db.close();
      }
    }
  }
}

Future<void> main(List<String> args) async {
  if (args.isNotEmpty) throw const FormatException('H8.1 只接受固定离线题面');
  final Json plan = jsonDecode(File('$archive/cases.json').readAsStringSync());
  final Json prior = jsonDecode(
    File(
      'docs/research/runs/2026-12-31-h7-free-02/free.json',
    ).readAsStringSync(),
  );
  await isolated(() => matrix(plan, prior['retrieval']['policy']));
}
