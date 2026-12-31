// Offline only. Real authorized SQLite reads, independent long-event replay.
// The unconstrained H7.1 wire serves only as a local size counter.
import 'dart:convert';
import 'dart:io';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_agent/src/harness/bounded_context.dart';
import 'package:novel_agent/src/harness/materials.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';

import 'h7_baseline.dart' as base;
import 'h7_bounded.dart' as bounded;
import 'h7_retrieval_fixture.dart';

const archive = 'docs/research/runs/2026-12-31-h75';
void require(bool ok, String reason) {
  if (!ok) throw StateError(reason);
}

class _Updates extends FixtureNovelModel implements ChapterExtractor {
  _Updates(this.n, this.probe);
  final int n;
  final Json probe;
  @override
  Future<List<Occurrence>> extractChapter(ChapterInput c) async {
    if (c.number != 1 && c.number != n) return [];
    final String line = c.number == 1 ? probe['old'] : probe['line'];
    final a = c.body.indexOf(line);
    return [
      Occurrence.fromJson({
        'subject': '安九',
        'property': '拆信',
        'observer': '林舟',
        'actors': ['林舟'],
        'value': line,
        'operation': 'set',
        'dependencies': [],
        'evidence': {'start': a, 'end': a + line.length, 'text': line},
      }),
    ];
  }
}

Future<void> prepare(
  SqliteLibrary db,
  Database sql,
  Json plan,
  int size,
  int n,
) async {
  base.seedBook(sql, size);
  final Json update = plan['probes'].last;
  void fill(int i, String text) {
    setBody(sql, i, ('${'潮' * 300}$text').padRight(2000, '雨'));
  }

  fill(1, update['old']);
  for (var i = 3; i <= 10; i++) {
    fill(i, '同名画家罗舒提到渡舟，第$i张画。');
  }
  fill(n, [for (final Json p in plan['probes']) p['line']].join());
  await LibraryService(db, model: _Updates(n, update)).executeChange(
    LibraryCommand(
      requestId: 'update',
      expectedRevision: db.revision,
      target: CommandTarget.work(book),
      operation: 'rebuildMemory',
      payload: {},
    ),
  );
  for (final (at, line) in [
    (n - 1, update['old']),
    (size - 1, update['line']),
  ]) {
    require(
      db.stateAt(book, at).values.single['value'] == line,
      'effective knowledge',
    );
  }
}

// One piece of independently located evidence among repeated near reads.
// The expected chapter is used for grading only, never passed to ranking.
Json locate(SqliteLibrary db, Json p, int size, int expected) {
  final memory = p['id'] == 'update';
  final q = historyRequest(
    db,
    target: size,
    rights: ['read', if (memory) 'memory'],
  );
  final scope = historical(
    last: size - 1,
    until: size - 1,
    kind: memory ? HistoryKind.memory : HistoryKind.prose,
    aliases: {
      if (p['alias'] != null) p['subject']: [p['alias'] as String],
    },
  );
  final watch = Stopwatch()..start();
  final page = db.locateHistory(
    q,
    HistoryQuery(p['word'], subject: p['subject'], property: p['property']),
    scope: scope,
  );
  final locateUs = watch.elapsedMicroseconds;
  watch.reset();
  final hits = page.locations.isEmpty ? <Json>[] : page.select([0]).read();
  final readUs = watch.elapsedMicroseconds;
  final absent = p['line'] == '';
  require(
    page.status == (absent ? HistoryStatus.noMatch : HistoryStatus.ok),
    'coverage ${p['id']}',
  );
  if (!absent) {
    final h = hits.single;
    final String quote = h['quote'];
    require(
      h['chapter'] == expected && quote.contains(p['support']),
      'wrong origin ${p['id']} $expected',
    );
    if (memory) {
      final f = db.stateAt(book, size - 1).values.single;
      ChapterEvidence.fromJson(
        f['evidence'],
      ).verify(db.body(book, 'c$expected', 'v$expected'));
      require(
        h['version'] == 'v$expected/${digest(quote)}' &&
            !quote.contains(p['old']) &&
            f['versionId'] == 'v$expected' &&
            jsonDecode(quote)['value'] == f['value'],
        'stale fact',
      );
    } else {
      require(
        h['version'] == 'v$expected' &&
            db
                    .body(book, 'c$expected', 'v$expected')
                    .substring(h['start'], h['end']) ==
                quote,
        'stale quote',
      );
    }
  }
  return {
    'locateUs': locateUs,
    'readUs': readUs,
    'scanned': page.scanned,
    'status': page.status.name,
    'hits': hits,
  };
}

Future<Json> trace(
  SqliteLibrary db,
  Json plan,
  Json p,
  int size,
  int turns,
  String position,
  int chapter,
  int at,
  int sample,
  File output,
) async {
  final located = locate(db, p, size, chapter);
  final List<Json> hits = located.remove('hits');
  final memory = p['id'] == 'update';
  final fixed = <String, dynamic>{
    'goal': '核实获准材料中的「${p['word']}」，无依据时说明缺口。',
    'target': 1,
    'permission': 1,
    'policy': 'h1-v1',
    'selection': Selection(
      book,
      'c$size',
      'v$size',
      db.body(book, 'c$size', 'v$size'),
      0,
      8,
    ).visible,
    'until': size,
    'tools': [Tool.search.description, if (memory) Tool.knowledge.description],
  };
  final near = ReadingRoom(book, size, [
    Passage(
      work: book,
      chapter: size - 1,
      version: 'v${size - 1}',
      start: 0,
      end: 2000,
      load: () => db.body(book, 'c${size - 1}', 'v${size - 1}'),
    ),
  ]);
  final source = ReadingRoom(book, size, [
    for (final h in hits)
      Passage(
        work: book,
        chapter: h['chapter'],
        version: h['version'],
        start: h['start'],
        end: h['end'],
        source: Source.values.byName(h['source']),
        load: () => h['quote'],
      ),
  ]);
  final binding = bounded.binding(
    revision: digest([size, p['id'], position, turns]),
  );
  final history = <Json>[], events = <ContextEvent>[], metrics = <List<int>>[];
  final sink = output.openSync(mode: FileMode.write);
  late Json metric;
  final window = BoundedContext(onMeasure: (v) => metric = v);
  final refs = <String>{};
  var balance = 20000000;
  String? basis;
  final signatures = <String>[];
  try {
    for (var i = 1; i <= turns; i++) {
      final profile = db.profileAuthorContext(book, 'c$size');
      basis ??= profile['basisDigest'];
      require(
        basis == profile['basisDigest'] && profile['heads'] == size,
        'baseline changed',
      );
      final evidence = i == at;
      final tool = evidence && memory ? Tool.knowledge : Tool.search;
      final args = {
        'query': evidence ? (p['alias'] ?? p['word']) : base.marker(i),
      };
      final o = (evidence ? source : near).query(
        tool,
        args,
        () => 'e$i',
        (_) {},
      );
      final List matches = o['matches'];
      require(matches.length == (evidence ? hits.length : 1), 'ambiguous hit');
      if (evidence && matches.isNotEmpty) refs.add('e$i');
      final action = {'kind': 'tool', 'name': tool.name, 'args': args};
      final event = <String, dynamic>{'decision': action, 'observation': o};
      history.add(event);
      events.add(ContextEvent(binding, i, event));
      final pin = utf8.encode(
        '${jsonEncode({
          'sequence': i,
          'decision': action,
          'scanned': o['scanned'],
          'gap': ?o['gap'],
          'truncated': o['truncated'],
          'matches': [for (final m in matches) Map.of(m)..remove('quote')],
        })}\n',
      );
      sink.writeFromSync(pin);
      sink.flushSync();
      final watch = Stopwatch()..start();
      final remaining = <String, dynamic>{
        'tools': turns - i,
        'decisions': turns - i + 1,
        'readUnitsPerQuery': 4096,
        'time': 10000 - i,
      };
      final raw = jsonEncode(
        base.wire({...fixed, 'history': history, 'remaining': remaining}),
      );
      final rawBytes = utf8.encode(raw).length;
      watch.stop();
      final frame = ContextFrame(
        binding: binding,
        task: fixed,
        events: events,
        remaining: remaining,
        requiredRefs: refs,
        budget: bounded.budget(plan['limits']['units'], remaining: balance),
      );
      await window.decide(
        read: (_) => frame,
        verify: (id, pin) {
          final h = hits.single;
          return id == 'e$at' && digest({...h, 'ref': id}) == digest(pin);
        },
        script: (j) async {
          final List groups = j['history'];
          final citations = <String>[];
          var cursor = 0;
          for (final e in groups) {
            if (e['navigationOnly'] case final Json nav) {
              require(
                nav['first'] == cursor + 1 && nav['last'] <= i - 2,
                'coverage',
              );
              for (; cursor < nav['last']; cursor++) {
                require(
                  cursor + 1 != at &&
                      digest(history[cursor]['observation']['scanned']) ==
                          digest(nav['scanned']),
                  'lost evidence',
                );
              }
              continue;
            }
            require(
              jsonEncode(e) == jsonEncode(history[cursor++]),
              'event changed',
            );
            for (final h in e['observation']['matches']) {
              final String quote = h['quote'];
              if (p['support'] != null && quote.contains(p['support'])) {
                citations.add(h['ref']);
              }
              require(
                p['old'] == null || !quote.contains(p['old']),
                'stale knowledge',
              );
            }
          }
          require(
            cursor == i &&
                digest(citations) == digest(refs.toList()) &&
                digest(j['remaining']) == digest(remaining),
            'unsupported claim',
          );
          return citations.isEmpty
              ? {'kind': 'ask', 'text': '已读范围证据不足。'}
              : {'kind': 'answer', 'text': '依据已定位。', 'refs': citations};
        },
      );
      final units = metric['units'] as int;
      require(
        !metric['stopped'] &&
            metric['lostRefs'].isEmpty &&
            units <= plan['limits']['units'],
        'unsafe wire',
      );
      signatures.add(metric['wireSha256']);
      metrics.add([
        profile['basisUs'],
        profile['catalogUs'],
        watch.elapsedMicroseconds,
        metric['buildUs'],
        raw.length,
        units,
        rawBytes,
        metric['bytes'],
        matches.isEmpty ? 0 : matches.single['quote'].length,
        pin.length,
        metric['segment'],
      ]);
      balance -= units;
    }
    require(
      sink.lengthSync() == metrics.fold<int>(0, (s, e) => s + e[9]),
      'journal size',
    );
  } finally {
    sink.closeSync();
  }
  return {
    'chapters': size,
    'turns': turns,
    'position': position,
    'probe': p['id'],
    'sample': sample,
    ...located,
    'at': at,
    'refs': refs.toList(),
    'signature': digest(signatures),
    if (hits.isNotEmpty)
      'source': {
        for (final e in hits.single.entries)
          if (e.key != 'quote') e.key: e.value,
      },
    'rows': metrics,
  };
}

Future<void> main() async {
  final Json plan = jsonDecode(File('$archive/cases.json').readAsStringSync());
  for (final size in (plan['scales'] as List).map((s) => s[0] as int).toSet()) {
    for (final String pos in plan['positions']) {
      int index(int n) => switch (pos) {
        'first' => 1,
        'middle' => n ~/ 2,
        _ => n,
      };
      final chapter = pos == 'first'
          ? 2
          : pos == 'last'
          ? size - 2
          : size ~/ 2;
      final site = AuthorSite.create();
      final dir = Directory('.local/${site.token}');
      late Database sql;
      final db = site.open(onOpen: (d) => sql = d);
      try {
        await prepare(db, sql, plan, size, chapter);
        for (final scale in plan['scales']) {
          if (scale[0] != size) continue;
          final int turns = scale[1];
          for (final p in plan['probes']) {
            for (var sample = 0; sample < plan['samples']; sample++) {
              final row = await trace(
                db,
                plan,
                p,
                size,
                turns,
                pos,
                chapter,
                index(turns),
                sample,
                File('${dir.path}/trace.jsonl'),
              );
              stdout.writeln(jsonEncode(row));
            }
          }
        }
      } finally {
        db.close();
        dir.deleteSync(recursive: true);
      }
    }
  }
}
