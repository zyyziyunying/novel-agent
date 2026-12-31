// Run from the repository root. No HTTP client, secrets or input path.
// Synthetic events only. A full replay may exceed the dispatch limit and is
// never submitted to a model or used to extend the H5 session allowance.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:novel_agent/novel_agent.dart';
import 'package:novel_agent/src/harness/harness.dart';
import 'package:novel_agent/src/harness/materials.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_agent/src/openai_context.dart';
import 'package:novel_agent/src/openai_decision.dart';
import 'package:novel_agent/src/openai_responses.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';

Json size(Object value) {
  final text = jsonEncode(value);
  return {'bytes': utf8.encode(text).length, 'units': text.length};
}

Json wire(Json view) => generationBody(
  decisionInput(
    OpenAiWriter.sol,
    view,
    child: false,
    layout: ContextLayout.events,
  ),
  2048,
);

// Fixed, catalog, history and tail are JSON fragments of the projection.
// Observations and references are nested diagnostics, not additive terms.
Json measure(Json view, Json body) {
  final base = Map.of(view);
  final history = base.remove('history') as List;
  final remaining = base.remove('remaining');
  final catalog = base.remove('catalog') ?? [];
  final observations = [
    for (final e in history)
      if (e['observation'] != null) e['observation'],
  ];
  return {
    'wire': size(body),
    'projection': size(view),
    'fixed': size(base),
    'catalog': size(catalog),
    'history': size(history),
    'tail': size(remaining),
    'observations': size(observations),
    'references': size([
      for (final o in observations)
        for (final h in o['matches'] ?? []) Map.of(h)..remove('quote'),
    ]),
  };
}

const work = 'ferry';
String marker(int i) => '客舟第$i号';
String chapter(int i, int count) {
  final content = i == count
      ? '林舟在渡口等信。'
      : i == count - 1
      ? [for (var n = 1; n <= 80; n++) marker(n)].join('，')
      : '渡口第$i日，船灯次第亮起。';
  return content.padRight(2000, '水');
}

// Minimal format-6 fixture for measuring the real H5 work manifest. Seeding
// bypasses creation cost and deliberately adds no memory or review decisions.
void seedBook(Database db, int count) {
  db.execute('BEGIN');
  try {
    db.execute('INSERT INTO works VALUES(?,?,?,NULL)', [work, '渡口', '[]']);
    for (var i = 1; i <= count; i++) {
      final text = chapter(i, count);
      final hash = sha256.convert(utf8.encode(text)).toString();
      db.execute('INSERT INTO objects VALUES(?,?)', [hash, text]);
      db.execute('INSERT INTO chapters VALUES(?,?,?,?,?,0)', [
        work,
        'c$i',
        i,
        '渡口',
        'v$i',
      ]);
      db.execute('INSERT INTO versions VALUES(?,?,?,1,NULL,?,0,?)', [
        work,
        'c$i',
        'v$i',
        hash,
        text.length,
      ]);
    }
    db.execute('COMMIT');
  } catch (_) {
    db.execute('ROLLBACK');
    rethrow;
  }
}

Future<List<Json>> benchmark(
  int count,
  int turns, {
  int repetitions = 3,
}) async {
  final site = AuthorSite.create();
  final dir = Directory('.local/${site.token}');
  final store = site.open();
  try {
    final sql = sqlite3.open(
      '${dir.path}/${SqliteLibrary.fileName}',
      mode: OpenMode.readWrite,
    );
    try {
      seedBook(sql, count);
    } finally {
      sql.dispose();
    }
    final rows = <Json>[];
    final room = ReadingRoom(work, count, [
      for (var i = count - 1; i >= count - 8; i--)
        Passage(
          work: work,
          chapter: i,
          version: 'v$i',
          start: 0,
          end: 2000,
          load: () => store.body(work, 'c$i', 'v$i'),
        ),
    ]);
    late Json first;
    final h = Harness(
      id: 'offline',
      workspace: 'fixture',
      revision: 1,
      goal: '核实船名，别把听说写成亲见。',
      target: 1,
      permission: 1,
      selection: Selection(
        work,
        'c$count',
        'v$count',
        store.body(work, 'c$count', 'v$count'),
        0,
        8,
      ),
      allowed: [Tool.read, Tool.search],
      room: room,
      now: () => 0,
      deadline: 10000,
      newReference: () => throw StateError('no dispatch'),
      decide: (input) async {
        first = input;
        return {'kind': 'stop', 'text': '只取初始投影'};
      },
    );
    await h.start();
    final file = File('${dir.path}/events.jsonl');
    for (var sample = 0; sample < repetitions; sample++) {
      final history = <Json>[];
      var ref = 0;
      String? basis;
      final sink = file.openSync(mode: FileMode.write);
      try {
        for (var i = 1; i <= turns; i++) {
          final stats = store.profileAuthorContext(work, 'c$count');
          basis ??= stats['basisDigest'];
          if (stats.remove('basisDigest') != basis ||
              stats.remove('catalogDigest') != digest(room.catalog) ||
              stats['heads'] != count) {
            throw StateError('基线变化');
          }
          final args = {'query': marker(i)};
          final observation = room.query(
            Tool.search,
            args,
            () => 'e${++ref}',
            (_) {},
          );
          if (observation['matches'].length != 1) throw StateError('轨迹变化');
          final event = {
            'decision': {'kind': 'tool', 'name': 'search', 'args': args},
            'observation': observation,
          };
          history.add(event);
          // Only the event pin and action metadata reach this temporary file.
          final line = utf8.encode(
            '${jsonEncode({
              'sequence': i,
              'run': 'offline',
              'decision': event['decision'],
              'scanned': observation['scanned'],
              'truncated': observation['truncated'],
              'matches': [for (final m in observation['matches']) Map.of(m)..remove('quote')],
            })}\n',
          );
          final before = sink.lengthSync();
          sink.writeFromSync(line);
          sink.flushSync();
          final watch = Stopwatch()..start();
          final view = <String, dynamic>{
            ...first,
            'history': history,
            'remaining': {
              'tools': turns - i,
              'decisions': turns - i + 1,
              'readUnitsPerQuery': room.limit,
              'time': 10000 - i,
            },
          };
          final body = wire(view);
          final serialized = jsonEncode(body);
          final bytes = utf8.encode(serialized);
          watch.stop();
          if (digest(simulationProjection(body)) != digest(view)) {
            throw StateError('投影还原不一致');
          }
          rows.add({
            'chapters': count,
            'turns': turns,
            'sample': sample,
            'turn': i,
            'trigger': 'full',
            ...stats,
            ...measure(view, body),
            'readUnits': (observation['scanned'] as List).fold<int>(
              0,
              (s, m) => s + (m['units'] as int),
            ),
            'appendedBytes': sink.lengthSync() - before,
            'buildUs': watch.elapsedMicroseconds,
            'sha256': sha256.convert(bytes).toString(),
          });
        }
      } finally {
        sink.closeSync();
      }
    }
    return rows;
  } finally {
    store.close();
    dir.deleteSync(recursive: true);
  }
}

Future<void> main() async {
  for (final (n, t) in [
    (100, 5),
    (100, 20),
    (100, 80),
    (500, 20),
    (1000, 20),
    (1000, 80),
  ]) {
    for (final row in await benchmark(n, t)) {
      stdout.writeln(jsonEncode(row));
    }
  }
}
