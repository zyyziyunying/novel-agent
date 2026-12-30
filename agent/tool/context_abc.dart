// Isolated, offline comparison. Only a mock callback ever sees C. The L1
// journal records its B input; C wire images are captured in memory only.
import 'dart:convert';
import 'dart:io';

import 'package:novel_agent/src/harness/protocol.dart' show digest;
import 'package:novel_agent/src/openai_context.dart';
import 'package:novel_agent/src/openai_responses.dart';
import 'package:novel_contracts/novel_contracts.dart';

import 'context_lab.dart' as lab;
import 'openai_l1.dart' as l1;

const _mode = {'mode': 'explicit'};
const _countFields = {'input', 'model', 'text', 'reasoning', 'truncation'};
const _generationFields = {
  ..._countFields,
  'store',
  'service_tier',
  'max_output_tokens',
};

void _check(bool ok) {
  if (!ok) throw const FormatException('显式缓存离线对照不匹配');
}

/// The first four stable boundaries in the five-decision leader fixture.
/// No inference about actual prefix token length, writes or lookup success.
Json explicitBody(Json b, {required bool count}) {
  object(b, count ? _countFields : _generationFields);
  _check(b['model'] == OpenAiWriter.sol.id && b['truncation'] == 'disabled');
  if (!count) {
    _check(
      b['store'] == false &&
          b['service_tier'] == 'default' &&
          b['max_output_tokens'] == 2048,
    );
  }
  final view = simulationProjection(b);
  final messages = (b['input'] as List).cast<Json>();
  _check(messages.length == 3 + (view['history'] as List).length);
  final lead = view.containsKey('collaboration');
  _check(!lead || messages.length <= 7);
  final input = List<Json>.of(messages);
  for (var i = 1; lead && i <= 4 && i < input.length - 1; i++) {
    input[i] = {
      'role': 'user',
      'content': [
        {
          'type': 'input_text',
          'text': messages[i]['content'],
          'prompt_cache_breakpoint': _mode,
        },
      ],
    };
  }
  return {...b, 'input': input, if (!count) 'prompt_cache_options': _mode};
}

/// Independently unwrap content before giving the simulation its usual
/// input. Missing marks, implicit fallback and extra fields must fail.
Json restoreEvents(Json c, {required bool count}) {
  final out = Map.of(c);
  if (!count) {
    _check(jsonEncode(out.remove('prompt_cache_options')) == jsonEncode(_mode));
  }
  final input = List<Json>.from(c['input']);
  final marked = <int>[];
  for (final (i, msg) in input.indexed) {
    if (msg['content'] is String) continue;
    object(msg, {'role', 'content'});
    _check(i > 0 && i < input.length - 1 && msg['role'] == 'user');
    final part = object((msg['content'] as List).single, {
      'type',
      'text',
      'prompt_cache_breakpoint',
    });
    _check(
      part['type'] == 'input_text' &&
          part['text'] is String &&
          jsonEncode(part['prompt_cache_breakpoint']) == jsonEncode(_mode),
    );
    input[i] = {'role': 'user', 'content': part['text']};
    marked.add(i);
  }
  out['input'] = input;
  final view = simulationProjection(out);
  final expected = view.containsKey('collaboration')
      ? (input.length - 2).clamp(0, 4)
      : 0;
  _check(
    marked.length == expected && marked.indexed.every((e) => e.$1 + 1 == e.$2),
  );
  _check(jsonEncode(explicitBody(out, count: count)) == jsonEncode(c));
  return out;
}

void checkPair(Json count, Json generation) {
  final b = restoreEvents(count, count: true);
  final g = restoreEvents(generation, count: false);
  _check(jsonEncode(generationBody(b, 2048)) == jsonEncode(g));
  _check(jsonEncode(count['input']) == jsonEncode(generation['input']));
}

int _marks(Json body) =>
    (body['input'] as List).where((m) => m['content'] is List).length;

void checkContinuation(Json previous, Json current) {
  final first = restoreEvents(previous, count: false);
  final next = restoreEvents(current, count: false);
  _check(jsonEncode(first['text']) == jsonEncode(next['text']));
  final prior = (previous['input'] as List)
      .take(previous['input'].length - 1)
      .toList();
  _check(
    jsonEncode(prior) ==
        jsonEncode((current['input'] as List).take(prior.length).toList()),
  );
}

/// Use the existing mock ledger for reservations and all stop conditions.
/// No port, provider, credential or live launch parameter is available.
Future<Json> mockExplicit(Directory dir, {l1.Reply? fixture}) async =>
    l1.rehearsePair(
      dir,
      layout: ContextLayout.events,
      reply: (count, b, n) async {
        final c = explicitBody(b, count: count);
        final restored = restoreEvents(c, count: count);
        _check(jsonEncode(restored) == jsonEncode(b));
        if (fixture != null) return fixture(count, c, n);
        return l1.simulate(count, restored, n);
      },
    );

Json _read(Directory dir, Json report) {
  final record = jsonDecode(
    File('${dir.path}/${report['batch']}.json').readAsStringSync(),
  );
  final data = record['data'] as Json;
  _check(
    report['mock'] == true &&
        report['complete'] == true &&
        report['template'] == eventTemplate &&
        report['heldMicroUsd'] == 0 &&
        digest(data) == record['hash'] &&
        digest(data['plan']) == report['manifest'],
  );
  return data;
}

Json _results(Json report) => {
  'assessment': report['assessment'],
  'outcomes': [
    for (final Json o in report['outcomes'])
      Map.of(o)
        ..remove('firstResultMs')
        ..remove('totalMs'),
  ],
};

Future<Json> compareABC(Directory base) async {
  final abDir = base.createTempSync('ab-');
  final ab = await lab.comparePublic(abDir);
  final bDir = abDir.listSync().whereType<Directory>().singleWhere(
    (d) => l1.inspectPairMock(d)['manifest'] == ab['eventsManifest'],
  );
  final b = l1.inspectPairMock(bDir);
  final baseline = _read(bDir, b);
  final cDir = base.createTempSync('explicit-');
  final wires = <int, Json>{};
  final c = await mockExplicit(
    cDir,
    fixture: (count, body, n) async {
      _check(!wires.containsKey(n));
      wires[n] = body;
      return l1.simulate(count, restoreEvents(body, count: count), n);
    },
  );
  final replay = _read(cDir, c);
  _check(
    b['manifest'] == c['manifest'] &&
        digest(_results(b)) == digest(_results(c)),
  );
  final plan = replay['plan'];
  _check(
    plan['inputPerCall'] == 4096 &&
        plan['outputPerCall'] == 2048 &&
        plan['retries'] == 0 &&
        plan['rootMicroUsd'] == 307200 &&
        plan['maxMicroUsd'] == 614400,
  );
  String key(Json row) =>
      jsonEncode([row['root'], row['run'], row['kind'], row['key']]);
  final expected = {for (final Json row in baseline['attempts']) key(row): row};
  final wireHashes = <String, String>{};
  final counts = <String, Json>{};
  final traces = <String, List<Json>>{};
  final rows = (replay['attempts'] as List).cast<Json>();
  _check(rows.length == 20 && wires.length == rows.length);
  for (final (index, row) in rows.indexed) {
    final reference = expected.remove(key(row))!;
    final wire = wires[index + 1]!;
    wireHashes[key(row)] = digest(jsonEncode(wire));
    final count = row['kind'] == 'count';
    _check(
      jsonEncode(restoreEvents(wire, count: count)) ==
              jsonEncode(reference['body']) &&
          (count || digest(row['decision']) == digest(reference['decision'])) &&
          row['reserve'] == (count ? 0 : 30720),
    );
    if (count) {
      counts[row['key']] = wire;
      continue;
    }
    checkPair(counts.remove(row['key'])!, wire);
    final group = (row['root'] as String).split('/').first;
    final run = row['run'];
    final readers =
        (c['outcomes'] as List).singleWhere(
              (o) => o['case'] == '$group/pair',
            )['readers']
            as List;
    final reader = readers.indexWhere((r) => r['run'] == run);
    _check(run == 'leader' || reader >= 0);
    final role = run == 'leader' ? 'leader' : 'reader-${reader + 1}';
    (traces['$group/$role'] ??= []).add(wire);
  }
  _check(counts.isEmpty && expected.isEmpty && traces.length == 4);
  final sessions = <Json>[];
  for (final Json summary in ab['sessions']) {
    final name = "${summary['group']}/${summary['role']}";
    final trace = traces[name]!;
    _check(trace.length == summary['decisions']);
    var retained = 0;
    for (var i = 1; i < trace.length; i++) {
      checkContinuation(trace[i - 1], trace[i]);
      if (_marks(trace[i - 1]) > 0) retained++;
    }
    final marks = trace.map(_marks).toList();
    _check(
      name == 'D/leader'
          ? jsonEncode(marks) == '[1,2,3,4,4]'
          : marks.every((n) => n == 0),
    );
    sessions.add({
      ...summary,
      'explicitRequestBytes': trace.fold<int>(
        0,
        (n, q) => n + utf8.encode(jsonEncode(q)).length,
      ),
      'marksByRequest': marks,
      'transitionsWithRetainedMarks': retained,
    });
  }
  return {
    'mode': 'public-mock-only',
    'snapshotManifest': ab['snapshotManifest'],
    'eventsManifest': ab['eventsManifest'],
    'explicitPolicy': 'sol-stable-first-four-v1',
    'explicitWireDigest': digest(wireHashes),
    'model': OpenAiWriter.sol.id,
    'inputCap': 4096,
    'outputCap': 2048,
    'reserveMicroUsdPerGeneration': 30720,
    'sessions': sessions,
    'countGenerationPairs': c['counts'],
    'semanticMatch': true,
  };
}

Future<void> main(List<String> args) async {
  if (args.isNotEmpty) {
    stderr.writeln('仅允许无参数离线回放');
    exitCode = 64;
    return;
  }
  final root = Directory('.local').absolute..createSync();
  final result = await compareABC(root.createTempSync('context-abc-'));
  stdout.writeln(const JsonEncoder.withIndent('  ').convert(result));
}
