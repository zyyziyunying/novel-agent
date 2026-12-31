// Synthetic H8.1 inputs. Nothing in this driver opens a caller-supplied
// library, accepts an action from a network, or changes a runtime policy.
import 'dart:io';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_agent/src/harness/materials.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';

import 'h7_baseline.dart' show seedBook;
import 'h7_retrieval_fixture.dart'
    show book, historical, historyRequest, setBody;

const archive = 'docs/research/runs/2026-12-31-h81';
const _excerpt = '林舟在渡口等信。';

void require(bool condition, String reason) {
  if (!condition) throw StateError(reason);
}

String _number(int i) => i.toString().padLeft(2, '0');

String term(Json plan, String profile, int index) {
  if (index == 1) return '陈默';
  final prefix = switch (profile) {
    'repeat' => '舟',
    'distinct' => '证',
    'mixed' => plan['mixedCycle'][(index - 2) % 5],
    _ => throw ArgumentError.value(profile),
  };
  return '$prefix${_number(index)}';
}

// All hits start in block two. Using the same 447-unit window isolates
// repetition from passage length. Absent words occur only in unadopted text.
void prepare(Database sql, Json plan, int chapters, String profile) {
  seedBook(sql, chapters);
  void fill(int i, String line) =>
      setBody(sql, i, ('${'潮' * 256}$line').padRight(2000, '雨'));
  fill(2, plan['first']);
  final boats = StringBuffer(), hidden = StringBuffer();
  for (var i = 2; i <= 80; i++) {
    final k = _number(i);
    boats.write('舟$k');
    hidden.write('空$k');
    final change = switch (term(plan, profile, i)[0]) {
      '初' => '初$k${plan['initial']}',
      '改' => '改$k${plan['correction']}',
      _ => '',
    };
    fill(i + 1, '证$k，水手$k在第$i日目送渔船离港。$change');
  }
  fill(chapters - 1, boats.toString());
  setBody(sql, 2, '未采用的密信$hidden', old: true);
}

// The canonical expected source is kept outside the messages. A directory
// entry alone never supplies a ref.
typedef Probe = ({String query, Json? hit, int scan, int locateUs, int readUs});

List<Probe> collect(
  SqliteLibrary db,
  Json plan,
  int chapters,
  String profile, {
  int count = 80,
}) {
  final request = AuthorRequest.fromJson({
    ...historyRequest(
      db,
      target: chapters,
      rights: ['read'],
      text: plan['goal'],
    ).data,
    'end': _excerpt.length,
  });
  require(
    db.body(book, 'c$chapters', 'v$chapters').startsWith(_excerpt),
    'unverified selection',
  );
  final scope = historical(
    last: chapters - 1,
    until: chapters - 1,
    aliases: {},
  );
  final probes = <Probe>[];
  for (var i = 1; i <= count; i++) {
    final query = term(plan, profile, i);
    final watch = Stopwatch()..start();
    final page = db.locateHistory(request, HistoryQuery(query), scope: scope);
    try {
      final locateUs = watch.elapsedMicroseconds;
      final missing = query.startsWith('空');
      require(
        page.status == (missing ? HistoryStatus.noMatch : HistoryStatus.ok) &&
            page.scanned == (chapters - 1) * 2000 &&
            !page.more &&
            page.locations.length == (missing ? 0 : 1),
        'unexpected coverage $query',
      );
      watch.reset();
      final hit = missing ? null : page.select([0]).read().single;
      final readUs = missing ? 0 : watch.elapsedMicroseconds;
      if (hit != null) {
        final n = i == 1
            ? 2
            : query.startsWith('舟')
            ? chapters - 1
            : i + 1;
        final expected = db.body(book, 'c$n', 'v$n').substring(192, 639);
        require(
          expected.contains(query) &&
              !expected.contains('未采用的密信') &&
              hit['quote'] == expected &&
              hit['version'] == 'v$n' &&
              hit['chapter'] == n &&
              hit['start'] == 192 &&
              hit['end'] == 639 &&
              hit['source'] == 'prose',
          'wrong source $query',
        );
      }
      probes.add((
        query: query,
        hit: hit,
        scan: page.scanned,
        locateUs: locateUs,
        readUs: readUs,
      ));
    } finally {
      page.close();
    }
  }
  return probes;
}

typedef Turn = ({
  Json event,
  int scanned,
  Set<String> required,
  List<String> citations,
  String answer,
});

/// Build the event streams once per sample. Compare both strategies on
/// identical prefixes. No projected history ever re-enters this builder.
final class Trail {
  Trail(
    Json plan,
    int chapters,
    List<Probe> probes, {
    required this.split,
    required String policy,
  }) : task = {
         'goal': plan['goal'],
         'canEdit': false,
         'target': 1,
         'permission': 1,
         'policy': split ? policy : 'h1-v1',
         'selection': Selection(
           book,
           'c$chapters',
           'v$chapters',
           _excerpt,
           0,
           _excerpt.length,
         ).visible,
         'scope': {
           'kind': 'prose',
           'first': 1,
           'last': chapters - 1,
           'until': chapters - 1,
         },
         'until': chapters - 1,
         'tools': [Tool.search.description, if (split) Tool.read.description],
       } {
    final used = <String>{};
    String? witness, statement;
    var answer = '已读范围缺少证词。';

    void append(Tool tool, Json args, Json observation, int scan) {
      final action = {'kind': 'tool', 'name': tool.name, 'args': args};
      require(used.add(digest(action)), 'duplicate action');
      final citations = [?witness, ?statement];
      turns.add((
        event: {'decision': action, 'observation': observation},
        scanned: scan,
        required: split ? pins.keys.toSet() : citations.toSet(),
        citations: citations,
        answer: answer,
      ));
    }

    for (final p in probes) {
      if (turns.length >= 80) break;
      final lookup = <String, dynamic>{'query': p.query};
      final hit = p.hit;
      final location = hit == null ? null : (Map.of(hit)..remove('quote'));
      final args = location == null
          ? null
          : (Map.of(location)..remove('source'));
      if (split) {
        append(Tool.search, lookup, {
          'scanned': [
            if (location != null) {...location, 'returned': 0},
          ],
          'matches': [],
          'truncated': false,
          'gap': '${hit == null ? 'noMatch' : 'ok'}。仅定位，未回读。未匹配不等于不存在。',
        }, p.scan);
        // H7 rejects duplicate history actions. Different boat numbers
        // point to the same already-read window. Do not read it again.
        if (args == null ||
            turns.length == 80 ||
            used.contains(
              digest({'kind': 'tool', 'name': 'read', 'args': args}),
            )) {
          continue;
        }
      }
      final room = ReadingRoom(book, chapters - 1, [
        if (hit != null)
          Passage(
            work: book,
            chapter: hit['chapter'],
            version: hit['version'],
            start: hit['start'],
            end: hit['end'],
            load: () => hit['quote'],
          ),
      ]);
      final tool = split ? Tool.read : Tool.search;
      final params = split ? args! : lookup;
      final ref = 'e${pins.length + 1}';
      final o = room.query(tool, params, () => ref, (_) {});
      require(
        !o['truncated'] && o['matches'].length == (hit == null ? 0 : 1),
        'match count',
      );
      if (hit != null) {
        pins[ref] = {...hit, 'ref': ref};
        require(verify(ref, o['matches'].single), 'unverified grant');
        final String quote = hit['quote'];
        if (quote.contains(plan['first'])) {
          witness = ref;
          answer = '林舟只听船夫提过陈默的名字。';
        }
        for (final key in ['initial', 'correction']) {
          if (quote.contains(plan[key])) {
            statement = ref;
            answer = '林舟只听船夫提过陈默的名字。${plan[key]}';
          }
        }
      }
      append(tool, params, o, split ? 0 : p.scan);
    }
  }

  final Json task;
  final bool split;
  final turns = <Turn>[];
  final pins = <String, Json>{};
  bool verify(String ref, Json source) =>
      pins.containsKey(ref) && digest(pins[ref]!) == digest(source);
}

// Standalone CLI only. All nested AuthorSite / RunFile allocations stay
// under this one fresh directory, and only that directory is removed.
Future<void> isolated(Future<void> Function() action) async {
  final cwd = Directory.current;
  final root = Directory('${cwd.resolveSymbolicLinksSync()}/.local')
    ..createSync();
  require(
    root.resolveSymbolicLinksSync() == root.path,
    'unexpected local directory',
  );
  final temp = root.createTempSync('h81-');
  try {
    Directory.current = temp;
    await action();
  } finally {
    Directory.current = cwd;
    temp.deleteSync(recursive: true);
  }
}
