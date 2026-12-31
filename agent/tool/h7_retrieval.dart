// Offline replay. The decision script sees only returned text and a literal
// support rule. Source anchors and gold labels are for the verifier alone.
import 'dart:convert';
import 'dart:io';
import 'package:novel_agent/novel_agent.dart';
import 'package:novel_agent/src/harness/protocol.dart' show digest;
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';
import 'h7_retrieval_fixture.dart';

bool supported(List<Json> hits, List criteria) => criteria.every(
  (word) =>
      hits.any((hit) => (hit['quote'] as String).contains(word as String)),
);

Json audit(SqliteLibrary db, Json hit) {
  final String quote = hit['quote'];
  final n = hit['chapter'];
  final head = 'v$n';
  final body = db.body(book, 'c$n', head);
  var a = hit['start'] as int, b = hit['end'] as int;
  if (hit['source'] == 'fact') {
    final f = db
        .stateAt(book, 100)
        .values
        .singleWhere(
          (v) =>
              v['observer'] == jsonDecode(quote)['observer'] &&
              v['number'] == n,
        );
    final projection = jsonEncode({
      for (final k in ['subject', 'property', 'value', 'observer']) k: f[k],
    });
    if (quote != projection ||
        f['number'] != n ||
        f['versionId'] != head ||
        ![
          '$head/${digest(projection)}',
          "${f['node']}/${f['event']}",
        ].contains(hit['version'])) {
      throw StateError('错误的人物记忆');
    }
    final evidence = ChapterEvidence.fromJson(f['evidence']);
    evidence.verify(body);
    a = evidence.start;
    b = evidence.end;
  } else if (hit['version'] != head || body.substring(a, b) != quote) {
    throw StateError('过期正文');
  }
  return {
    ...hit,
    'anchor': [n, head, a, body.substring(a, b)],
    'digest': digest(quote),
  };
}

Future<void> replay(List<Json> cases, bool noise) async {
  final site = AuthorSite.create();
  late Database sql;
  late Json problem;
  Json? observation;
  final db = site.open(
    onOpen: (d) => sql = d,
    fixture: (j) async {
      if (j['history'].isEmpty) {
        return {
          'kind': 'tool',
          'name': problem['memory'] == true ? 'knowledge' : 'search',
          'args': {'query': problem['text']},
        };
      }
      observation = j['history'].first['observation'];
      return {'kind': 'answer', 'text': '仅记录已读范围', 'refs': []};
    },
  );
  try {
    buildFerry(sql, noise: noise);
    await remember(db, noise: noise);
    for (final c in cases) {
      problem = c;
      final memory = c['memory'] == true;
      final q = historyRequest(
        db,
        id: 'new-${c['id']}',
        observer: c['observer'],
      );
      final query = HistoryQuery(
        c['text'],
        subject: c['subject'],
        property: c['property'],
        version: c['version'],
      );
      final denied = c['observer'] != null && !memory;
      for (final mode in [
        'h5',
        if (!memory) ...['nearScan', 'nearRank'],
        'scan',
        'rank',
      ]) {
        final times = <List<int>>[];
        Json? first;
        for (var run = 0; run < 4; run++) {
          final watch = Stopwatch()..start();
          late List<Json> hits;
          late Json view;
          var locate = 0;
          if (mode == 'h5') {
            observation = null;
            if (!denied) {
              await db.author(
                historyRequest(
                  db,
                  id: 'old-${c['id']}-$run',
                  observer: c['observer'],
                ),
              );
              if (observation == null) throw StateError('未收到 H5 回读');
            }
            hits = [
              for (final h in observation?['matches'] ?? [])
                Map<String, dynamic>.of(h)..remove('ref'),
            ];
            view = {
              'status': denied
                  ? 'denied'
                  : observation!['truncated']
                  ? 'budget'
                  : hits.isEmpty
                  ? 'noMatch'
                  : 'ok',
              'scanned': [
                for (final s in observation?['scanned'] ?? []) s['chapter'],
              ],
            };
          } else {
            final near = mode.startsWith('near');
            final page = db.locateHistory(
              q,
              query,
              ranked: mode == 'rank' || mode == 'nearRank',
              scope: historical(
                first: near ? 93 : 1,
                kind: memory ? HistoryKind.memory : HistoryKind.prose,
              ),
            );
            locate = watch.elapsedMicroseconds;
            view = page.view;
            hits = page.locations.isEmpty
                ? []
                : page
                      .select(List.generate(page.locations.length, (i) => i))
                      .read();
          }
          times.add([locate, watch.elapsedMicroseconds - locate]);
          final value = {
            'view': view,
            'affirm': supported(hits, c['support']),
            'hits': [for (final hit in hits) audit(db, hit)],
          };
          if (first != null && digest(first) != digest(value)) {
            throw StateError('回放不一致');
          }
          first = value;
        }
        stdout.writeln(
          jsonEncode({
            'id': c['id'],
            'noise': noise,
            'mode': mode,
            ...first!,
            'us': times,
          }),
        );
      }
    }
  } finally {
    db.close();
    Directory('.local/${site.token}').deleteSync(recursive: true);
  }
}

void scale() {
  final site = AuthorSite.create();
  late Database sql;
  final db = site.open(onOpen: (d) => sql = d);
  try {
    buildFerry(sql, count: 1001);
    final q = historyRequest(db, target: 1001);
    final query = HistoryQuery('蓝印', subject: '陈澄');
    for (final end in [100, 500, 1000]) {
      final times = <int>[];
      final scope = historical(last: end, until: end);
      late HistoryPage page;
      for (var run = 0; run < 6; run++) {
        final watch = Stopwatch()..start();
        page = db.locateHistory(q, query, scope: scope);
        times.add(watch.elapsedMicroseconds);
      }
      stdout.writeln(jsonEncode({'end': end, 'view': page.view, 'us': times}));
    }
  } finally {
    db.close();
    Directory('.local/${site.token}').deleteSync(recursive: true);
  }
}

Future<void> main() async {
  final cases = items(
    jsonDecode(
      File('docs/research/runs/2026-12-31-h73/cases.json').readAsStringSync(),
    ),
    (v) => v as Json,
  );
  for (final noise in [false, true]) {
    await replay(cases, noise);
  }
  scale();
}
