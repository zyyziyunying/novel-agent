// H8.2 fixed-tape comparison. Grading expectations stay outside the host.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_agent/src/harness/bounded_context.dart';
import 'package:novel_agent/src/harness/evidence_window.dart';
import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';

import 'h7_bounded.dart' as h7;
import 'h8_evidence.dart' as h81;

const archive = 'docs/research/runs/2026-12-31-h82';

ContextBinding binding(Json task, {String run = 'lead'}) => (
  run: run,
  work: 'ferry',
  branch: 'h82',
  revision: digest(task),
  target: task['target'] as int,
  permission: task['permission'] as int,
  model: h7.binding().model,
  methods: 'none',
  rule: evidenceRule,
  child: false,
);

Json readJson(String name) => jsonDecode(File(name).readAsStringSync());

String policy() => readJson(
  'docs/research/runs/2026-12-31-h7-free-02/free.json',
)['retrieval']['policy'];

// This judge sees only what is visible this turn. It does not decide which
// evidence to retain. Expected refs and text are checked after delivery.
Json answer(Json view) {
  String? name, update;
  var text = '林舟只听船夫提过陈默的名字。';
  for (final e in view['history']) {
    for (final h in e['observation']?['matches'] ?? []) {
      final String quote = h['quote'];
      if (quote.contains('陈默这个名字，林舟只听船夫提过。')) name = h['ref'];
      final claim = RegExp('安九(?:改口)?说，[^。]+。').firstMatch(quote);
      if (claim != null) {
        update = h['ref'];
        text = '林舟只听船夫提过陈默的名字。${claim[0]}';
      }
    }
  }
  if (name == null) return {'kind': 'ask', 'text': '已读范围缺少证词。'};
  return {
    'kind': 'answer',
    'text': text,
    'refs': [name, ?update],
  };
}

Future<Json> runTrail(
  h81.Trail trail,
  int turns,
  int limit,
  RereadLimit quota,
) async {
  final id = binding(trail.task);
  final seen = <String, String>{};
  final rows = <List<int>>[], proofs = <Json>[];
  var peak = 0, calls = 0, balance = 20000000;
  Json? measured;
  final window = EvidenceWindow(
    binding: id,
    task: trail.task,
    split: trail.split,
    quota: quota,
    current: (b) => b == id,
    currentSource: (ref, fingerprint) => seen[ref] == fingerprint,
    permits: (v) => !jsonEncode(v).contains('未采用的密信'),
    onMeasure: (m) => measured = m,
  );
  for (var i = 1; i <= turns; i++) {
    final turn = trail.turns[i - 1];
    final Json raw = turn.event;
    final List hits = raw['observation']['matches'];
    final ingest = Stopwatch()..start();
    for (final Json h in hits) {
      seen[h['ref']] = digest(h);
    }
    // No future events, hints, expected answers or requiredRefs go in.
    window.append(i, raw);
    ingest.stop();
    final left = <String, dynamic>{
      'tools': turns - i,
      'decisions': turns - i + 1,
      'readUnitsPerQuery': 4096,
      'time': 10000 - i,
    };
    final before = balance;
    measured = null;
    Json? result;
    final decision = Stopwatch()..start();
    final script = Stopwatch();
    try {
      result = await window.decide(
        budget: h7.budget(limit, remaining: balance),
        remaining: left,
        preview: true,
        script: (view) async {
          script.start();
          calls++;
          h81.require(
            digest(view['remaining']) == digest(left),
            'balance changed',
          );
          final response = answer(view);
          script.stop();
          return response;
        },
      );
    } on Denied catch (e) {
      if (e.reason != 'inputLimit' ||
          measured?['stopped'] != true ||
          calls != i - 1) {
        rethrow;
      }
    }
    decision.stop();
    final m = measured!;
    final int size = m['units'];
    h81.require(
      m['limit'] == limit &&
          m['cursor'] == i &&
          (size > limit) == (result == null) &&
          m['stopped'] == (result == null) &&
          m['dependencies'] == seen.length,
      'invalid receipt',
    );
    if (result != null) {
      h81.require(
        result['kind'] == (turn.citations.isEmpty ? 'ask' : 'answer') &&
            result['text'] == turn.answer &&
            digest(result['refs'] ?? []) == digest(turn.citations),
        'unverified response',
      );
      balance -= size;
      peak = max(peak, size);
    }
    rows.add([
      size,
      m['bytes'],
      m['before'],
      m['folded'],
      m['segment'],
      m['visible'],
      m['dependencies'],
      turn.scanned,
      hits.isEmpty ? 0 : hits.single['quote'].length,
      m['buildUs'],
      decision.elapsedMicroseconds -
          script.elapsedMicroseconds -
          (m['buildUs'] as int),
      ingest.elapsedMicroseconds,
      script.elapsedMicroseconds,
    ]);
    proofs.add({
      'wire': m['wire'],
      'ranges': m['ranges'],
      'response': result,
      'balance': before,
    });
    if (result == null) break;
  }
  final Json manifest = window.dependencies;
  h81.require(
    manifest['sources'].length == seen.length &&
        window.usage['attempts'] == 0 &&
        window.usage['units'] == 0,
    'lost dependencies or unexpected read',
  );
  return {
    'result': calls < turns
        ? 'inputLimit'
        : proofs.last['response']['kind'] == 'ask'
        ? 'gap'
        : 'complete',
    'delivered': calls,
    'peak': peak,
    'total': 20000000 - balance,
    'sources': digest(manifest['sources']),
    'proof': digest(proofs),
    'last': proofs.last,
    'reread': window.usage,
    'frames': rows,
  };
}

Future<void> matrix(Json old, Json plan, String guide) async {
  h81.require(plan['rule'] == evidenceRule, 'wrong policy');
  for (final int n in old['chapters']) {
    for (final String profile in old['profiles']) {
      late Database sql;
      final db = AuthorSite.create().open(onOpen: (d) => sql = d);
      try {
        h81.prepare(sql, old, n, profile);
        for (var sample = 0; sample < plan['samples']; sample++) {
          final probes = h81.collect(db, old, n, profile);
          final sources = digest([
            for (final p in probes) [p.query, p.hit],
          ]);
          final trails = [
            for (final split in [false, true])
              h81.Trail(old, n, probes, split: split, policy: guide),
          ];
          for (final int turns in old['turns']) {
            final quota = profile == 'repeat'
                ? RereadLimit.none
                : turns == 20
                ? RereadLimit.twenty
                : RereadLimit.eighty;
            for (final int limit in old['caps']) {
              stdout.writeln(
                jsonEncode({
                  'chapters': n,
                  'profile': profile,
                  'sample': sample,
                  'turns': turns,
                  'cap': limit,
                  'probes': sources,
                  if (turns == old['turns'].first && limit == old['caps'].first)
                    'probeUs': [
                      for (final p in probes) [p.locateUs, p.readUs],
                    ],
                  'direct': await runTrail(trails.first, turns, limit, quota),
                  'split': await runTrail(trails.last, turns, limit, quota),
                }),
              );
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
  if (args.isNotEmpty) throw const FormatException('仅支持 H8.2 合成离线回放');
  final old = readJson('${h81.archive}/cases.json');
  final plan = readJson('$archive/cases.json');
  final guide = policy();
  await h81.isolated(() => matrix(old, plan, guide));
}
