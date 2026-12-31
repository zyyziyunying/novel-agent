// Synthetic inputs only. No existing store, model configuration or HTTP.
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';
import 'h7_baseline.dart' show seedBook;

const book = 'ferry';
const testimony = '陈默这个名字，林舟只听船夫提过。';
const aliasLine = '阿澄留下一枚蓝印，约在西桥。';
const aliasBook = {
  '陈澄': ['阿澄'],
};

void setBody(Database sql, int n, String text, {bool old = false}) {
  final hash = sha256.convert(utf8.encode(text)).toString();
  sql.execute('INSERT OR IGNORE INTO objects VALUES(?,?)', [hash, text]);
  if (old) {
    sql.execute("INSERT INTO versions VALUES('ferry',?,?,2,NULL,?,0,?)", [
      'c$n',
      'unused$n',
      hash,
      text.length,
    ]);
  } else {
    sql.execute(
      "UPDATE versions SET hash=?,units=? WHERE work='ferry' AND chapter=? AND id=?",
      [hash, text.length, 'c$n', 'v$n'],
    );
  }
}

void dispute(Database sql, int n) => sql.execute(
  "INSERT INTO impact_reviews VALUES('ferry',?,?,?,'{}',NULL)",
  ['issue$n', n, 'v$n'],
);

void buildFerry(Database sql, {bool noise = false, int count = 101}) {
  seedBook(sql, count);
  setBody(
    sql,
    2,
    '${'潮' * 255}$testimony${'浪' * (382 - 255 - testimony.length)}🌊${'雨' * 6000}',
  );
  for (var i = 3; i <= 10; i++) {
    setBody(sql, i, '蓝印只是一种花纹，第$i幅。陈默是画上同名的陌生人。');
  }
  setBody(sql, 42, aliasLine);
  setBody(sql, 64, '陈澄用过的旧伞上也有蓝印。');
  setBody(sql, 96, '船票编号为青鹭。');
  sql.execute(
    "INSERT INTO plans VALUES('ferry','later','future',1100,1100,'selected',?)",
    [
      jsonEncode({
        'version': 'later',
        'point': 'future',
        'first': 1100,
        'last': 1100,
        'title': '远航',
        'actors': [],
        'requires': '候船',
        'outcomes': ['离开'],
        'dependencies': [],
        'conceal': ['禁字'],
      }),
    ],
  );
  // Both variants have the same visible projection. Only forbidden content differs.
  final noiseText = noise ? '陈默、阿澄、蓝印、青鹭，密约已定。' : '空白';
  setBody(sql, 1, '${'雾' * 255}禁字$noiseText');
  setBody(sql, 12, noiseText);
  dispute(sql, 12);
  setBody(sql, 22, noiseText, old: true);
  setBody(sql, count, '林舟在渡口等信。$noiseText');
}

AuthorRequest historyRequest(
  SqliteLibrary db, {
  String id = 'g',
  String? observer,
  int target = 101,
  List<String> rights = const ['read', 'memory', 'edit', 'delegate', 'share'],
  String text = '核实姓名出处',
}) => AuthorRequest.fromJson({
  'work': book,
  'id': id,
  'op': 'start',
  'revision': db.revision,
  'chapter': 'c$target',
  'version': 'v$target',
  'start': 0,
  'end': 2,
  'text': text,
  'grants': rights,
  'observer': ?observer,
});

HistoryScope historical({
  HistoryKind kind = HistoryKind.prose,
  int first = 1,
  int last = 100,
  int until = 100,
  bool read = true,
  bool share = false,
  Map<String, List<String>> aliases = aliasBook,
}) => HistoryScope(
  work: book,
  first: first,
  last: last,
  until: until,
  kind: kind,
  read: read,
  share: share,
  aliases: aliases,
);

class _FerryMemory extends FixtureNovelModel implements ChapterExtractor {
  _FerryMemory(this.noise);
  final bool noise;
  @override
  Future<List<Occurrence>> extractChapter(ChapterInput c) async {
    Occurrence fact(String observer, String value) => Occurrence.fromJson({
      'subject': '陈默',
      'property': '姓名',
      'observer': observer,
      'value': value,
      'operation': 'set',
      'actors': ['林舟'],
      'dependencies': [],
      'evidence': {
        'start': 255,
        'end': 255 + testimony.length,
        'text': testimony,
      },
    });
    if (c.number == 42 || c.number >= 70 && c.number <= 86) {
      final name = c.number == 42 ? '阿澄' : '渡口第${c.number}日';
      return [
        Occurrence.fromJson({
          'subject': name,
          'property': '见闻',
          'observer': '小禾',
          'value': c.number == 42 ? '约在西桥' : '船灯亮起',
          'operation': 'set',
          'actors': ['小禾'],
          'dependencies': [],
          'evidence': {
            'start': 0,
            'end': c.number == 42 ? aliasLine.length : 14,
            'text': c.number == 42 ? aliasLine : c.body.substring(0, 14),
          },
        }),
      ];
    }
    return c.number == 2
        ? [if (noise) fact('船夫', '私下密约'), fact('林舟', '只听说过名字')]
        : [];
  }
}

Future<void> remember(SqliteLibrary db, {bool noise = false}) async {
  await LibraryService(db, model: _FerryMemory(noise)).executeChange(
    LibraryCommand(
      requestId: 'remember',
      expectedRevision: db.revision,
      target: CommandTarget.work(book),
      operation: 'rebuildMemory',
      payload: {},
    ),
  );
}
