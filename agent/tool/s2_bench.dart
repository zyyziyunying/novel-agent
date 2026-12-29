// Run from the repository root after exporting the S1 texts (see architecture).
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';

void check(bool value) {
  if (!value) throw StateError('S2 verification failed');
}

Future<void> main(List<String> args) async {
  final root = Directory('.local/s2');
  final texts = items(
    jsonDecode(File('${root.path}/texts.json').readAsStringSync()),
    (line) => items(line, readText),
  );
  final policy = jsonDecode(File('tool/s1/protocol.json').readAsStringSync());
  for (final int n in policy['sizes']) {
    for (int round = 1; round <= policy['rounds']; round++) {
      final site = args.contains('--author') ? AuthorSite.create() : null;
      final dir = site == null
          ? root.createTempSync('trial-')
          : Directory('.local/${site.token}');
      try {
        await trial(dir, texts.take(n).toList(), round, policy, site);
      } finally {
        dir.deleteSync(recursive: true);
      }
    }
  }
}

Future<void> trial(
  Directory dir,
  List<List<String>> texts,
  int round,
  Json policy,
  AuthorSite? site,
) async {
  final n = texts.length;
  final result = <String, dynamic>{
    'n': n,
    'round': round,
    'sqlite': sqlite3.version.libVersion,
  };
  final chapters = [
    for (int i = 0; i < n; i++)
      Chapter(
        id: 'c$i',
        number: i + 1,
        title: '第${i + 1}章',
        head: 'v1',
        versions: [TextVersion(id: 'v1', body: texts[i][0])],
      ),
  ];
  final work = NovelWork(
    id: 'w',
    title: 'S2',
    knowledgeLinks: [],
    chapters: chapters,
    proposals: [],
    memories: [],
    discussions: [],
  );
  final base = LibraryWorkspace(
    revision: site == null ? 0 : 1,
    works: [work],
    libraries: [],
    receipts: {},
  );
  if (site == null) {
    File(
      '${dir.path}/library-workspace.json',
    ).writeAsStringSync(jsonEncode(base.toJson()));
  }
  final timer = Stopwatch()..start();
  double ms() => timer.elapsedMicroseconds / 1000;
  SqliteLibrary open() => site?.open() ?? SqliteLibrary.open(dir);
  var store = open();
  if (site != null) await store.save(base, 0);
  var service = LibraryService(store);
  int size() => Directory('${dir.path}/store-v3')
      .listSync()
      .whereType<File>()
      .where((f) => !f.path.endsWith('.backup'))
      .fold(0, (a, f) => a + f.lengthSync());
  result['initialBytes'] = size();
  var rev = base.revision;
  Future<void> write(int i, String body, {bool restore = false}) async {
    final command = LibraryCommand(
      requestId: 'r$rev',
      expectedRevision: rev,
      target: CommandTarget.work('w'),
      operation: restore ? 'restoreVersion' : 'saveChapter',
      payload: {
        'chapterId': 'c$i',
        if (restore) 'versionId': 'v1' else 'body': body,
      },
    );
    final ack = await service.executeChange(command);
    check(
      ack['reused'] == false &&
          store.receipt(command.requestId)?.revision == ++rev,
    );
  }

  for (int i = 0; i < n; i++) {
    for (final body in texts[i].skip(1)) {
      await write(i, body);
    }
  }
  result['buildMs'] = ms();
  result['builtBytes'] = size();
  store.close();
  final path = '${dir.path}/${SqliteLibrary.fileName}';
  String id(int i, int j) =>
      j == 0 ? 'v1' : 'version-${i * 10 + j + base.revision}';
  final order = List.generate(n * 11, (i) => i);
  for (final compact in [false, true]) {
    final db = sqlite3.open(path);
    if (compact) {
      timer.reset();
      db.execute('VACUUM');
      result['compactMs'] = ms();
    }
    final versions = db.select(
      'SELECT chapter,id,parent,seq FROM versions ORDER BY rowid',
    );
    check(versions.length == n * 11);
    for (final v in versions) {
      final i = int.parse((v['chapter'] as String).substring(1));
      final j = (v['seq'] as int) - 1;
      check(
        v['id'] == id(i, j) && v['parent'] == (j == 0 ? null : id(i, j - 1)),
      );
    }
    check(db.select('SELECT count(*) AS n FROM objects').single['n'] == n * 11);
    db.dispose();
    timer.reset();
    store = open();
    service = LibraryService(store);
    await service.initialize();
    check(store.revision == rev);
    result[compact ? 'reopenMs' : 'restartMs'] = ms();
    for (final k in [
      ...order,
      ...([...order]..shuffle(Random(policy['seed'] + round))),
    ]) {
      final i = k ~/ 11, j = k % 11;
      check(store.body('w', 'c$i', id(i, j)) == texts[i][j]);
    }
    if (!compact) store.close();
  }
  result['compactBytes'] = size();
  timer.reset();
  await write(0, '', restore: true);
  result['restoreMs'] = ms();
  final restored = sqlite3.open(path);
  check(
    restored.select("SELECT head FROM chapters WHERE id='c0'").single['head'] ==
        'v1',
  );
  await write(0, '再编辑');
  final appended = restored
      .select("SELECT * FROM versions WHERE chapter='c0' AND seq=12")
      .single;
  check(
    appended['parent'] == 'v1' &&
        store.body('w', 'c0', appended['id']) == '再编辑',
  );
  check(
    restored.select("SELECT head FROM chapters WHERE id='c1'").single['head'] ==
        id(1, 10),
  );
  restored.dispose();
  check(store.body('w', 'c0', id(0, 10)) == texts.first.last);
  final samples = {'save': <double>[], 'read': <double>[], 'diff': <double>[]};
  String read(int i, int j) => store.body('w', 'c$i', id(i, j));
  for (int k = 0; k < policy['samples']; k++) {
    final i = [0, n ~/ 2, n - 1][k % 3], j = [0, 5, 10][k ~/ 3 % 3];
    timer.reset();
    final version = read(i, j);
    samples['read']!.add(ms());
    check(version == texts[i][j]);
    timer.reset();
    final a = read(i, j), b = read(i, (j + 5) % 15);
    final change = TextChange.between(a, b);
    samples['diff']!.add(ms());
    check(change.apply(a) == b);
    timer.reset();
    await write(i, '第$k次：$version');
    samples['save']!.add(ms());
  }
  if (site != null) {
    result['samples'] = {
      for (final e in samples.entries) e.key: e.value.toList(),
    };
  }
  for (final entry in samples.entries) {
    final values = entry.value..sort();
    final p95 = values[(values.length * .95).ceil() - 1];
    result[entry.key] = [
      (values[(values.length - 1) ~/ 2] + values[values.length ~/ 2]) / 2,
      p95,
    ];
    if (n == 1000) check(p95 <= policy['max_ms'][entry.key]);
  }
  store.close();
  stdout.writeln(jsonEncode(result));
}
