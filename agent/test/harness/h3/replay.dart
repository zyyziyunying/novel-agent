// Offline H3 comparison only. No arguments for credentials, data or hosts.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:novel_agent/novel_agent.dart';
import 'package:novel_agent/src/harness/harness.dart';
import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_agent/src/harness/materials.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_agent/src/harness/skills.dart';
import 'package:novel_agent/src/model.dart' show OfflineDecisionModel;
import 'package:novel_contracts/novel_contracts.dart';

import '../../story_test.dart' show plan;
import '../../support/library_commands.dart';
import '../door.dart';
import '../h2/scenario.dart';
import '../transport_test.dart' show prompt;

part 'legacy.dart';
part 'cases.dart';
part 'audit.dart';

void check(bool ok, Object why) {
  if (!ok) throw StateError('$why');
}

void same(Object a, Object b) => check(digest(a) == digest(b), '$a != $b');
dynamic read(String name) => jsonDecode(File(name).readAsStringSync());
const runs = 'docs/research/runs/2026-12-29';
final Json tide = (read('tool/s5/corpus.json') as List).singleWhere(
  (x) => x['id'] == 'tide-edit',
)['prompt'];
final String fragment = read('tool/s5/drafts.json')['tide-edit'].first;
final Json sample = read('tool/s8/case.json');
final Json frozen = read('$runs-s6/paths.json');
const work = 'work-a', forbidden = '未采用的资料不得进入提示';
Selection tideSelection() => Selection(
  work,
  'c',
  'version-7',
  tide['original'],
  tide['start'],
  tide['end'],
);

class Trial {
  Trial(this.id, this.group, this.limits);
  final String id, group;
  final Limits limits;
  final file = RunFile.create();
  Directory get root => Directory('.local/${file.token}/seed');
  late final RunLedger db;
  final clock = Stopwatch();
  final spans = <List<int>>[];
  int? first, total;
  final calls = <Json>[];
  final wires = <String, Json>{};
  void open(Json scope) {
    db = RunLedger.create(
      scope: scope,
      now: () => 0,
      file: file,
      limits: limits,
    );
    clock.start();
  }

  // Pair sends with reservations by run, even for identical blind prompts.
  Json sent(Json wire, String run, String role) {
    final e = db.events.lastWhere(
      (e) => e['kind'] == 'reserve' && e['run'] == run,
    );
    final key = e['data']['id'];
    same(digest(wire['messages']), e['data']['wire']);
    check(!wires.containsKey(key), 'duplicate $key');
    wires[key] = wire;
    final call = <String, dynamic>{'id': key, 'run': run, 'role': role};
    calls.add(call);
    return call;
  }

  http.Response respond(Json call, Json? result) {
    call.addAll({
      'http': result == null ? 429 : 200,
      'response': result,
      'usage': result == null ? null : [100, 20],
    });
    if (result == null) return http.Response('{}', 429);
    return http.Response.bytes(
      utf8.encode(
        jsonEncode({
          'model': 'deepseek-flash',
          'choices': [
            {
              'index': 0,
              'finish_reason': 'stop',
              'message': {'role': 'assistant', 'content': jsonEncode(result)},
            },
          ],
          'usage': {
            'prompt_tokens': 100,
            'completion_tokens': 20,
            'total_tokens': 120,
          },
        }),
      ),
      200,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );
  }

  Json finish(
    Json result,
    String status, {
    int reused = 1,
    int redelivery = 0,
    Json extra = const {},
  }) {
    final events = db.events;
    // The volatile S6 snapshot link has already been checked against SQLite.
    for (final e in events.where((e) => e['kind'] == 'reserve')) {
      final data = e['data'];
      data['wire'] = digest(wires[data['id']]!['messages']);
    }
    final record = <String, dynamic>{
      'id': id,
      'group': group,
      'limits': limits.json,
      'scope': db.scope,
      'events': events,
      'calls': calls,
      'charges': db.charges,
      'result': result,
      'status': status,
      'reused': reused,
      'redelivery': redelivery,
      ...extra,
    };
    for (final call in calls) {
      final wire = wires[call['id']]!;
      call['wire'] = digest(wire);
      call['ranges'] = ranges(wire);
    }
    check(!jsonEncode(wires).contains(forbidden), 'private');
    final metrics = audit(record, {for (final w in wires.values) digest(w): w});
    return {
      'record': record,
      'metrics': metrics,
      'wires': {for (final w in wires.values) digest(w): w},
      'us': {'first': first, 'total': total, 'wait': spans},
    };
  }
}

const archive = '$runs-h3';
Iterable<String> get matrix sync* {
  yield 'A/tide-edit';
  yield 'B/tide-edit';
  yield 'B/tide-retry';
  for (final id in cases.keys) {
    yield 'C/$id';
    yield 'D/$id';
  }
}

Future<Json> rebuild({void Function(Json)? measure}) async {
  final rows = <String, Json>{}, wires = <String, Json>{};
  for (final key in matrix) {
    final [group, id] = key.split('/');
    final value = group == 'A' || group == 'B'
        ? await legacy(id == 'tide-retry' ? 'B-retry' : group)
        : await modern(id, group);
    final Json record = value['record'];
    measure?.call({'key': key, ...value['us'] as Json});
    wires.addAll((value['wires'] as Json).cast<String, Json>());
    rows[key] = {
      'record': record,
      'metrics': value['metrics'],
      'binding': digest([key, record]),
    };
  }
  return {
    'schema': 'h3-1',
    'rows': rows,
    'wires': wires,
    'summary': summarize(rows),
  };
}

Future<void> main(List<String> args) async {
  if (args.isEmpty || args.single == '--clock') {
    final data = await rebuild(
      measure: args.isEmpty ? null : (j) => stderr.writeln(jsonEncode(j)),
    );
    stdout.writeln(jsonEncode(data));
  } else if (args.single == '--verify') {
    final Json data = read('$archive/paths.json');
    verify(data);
    print(const JsonEncoder.withIndent('  ').convert(data['summary']));
  } else {
    throw ArgumentError('仅支持 --clock 或 --verify');
  }
}
