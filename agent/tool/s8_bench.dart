// Run from the repo root. Only a synthetic workspace and loopback HTTP.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:genkit/io.dart';
import 'package:novel_agent/novel_agent.dart';
import 'package:novel_agent/src/local_http.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';
import '../test/support/library_commands.dart';

int bytes(Object v) => utf8.encode(jsonEncode(v)).length;
void check(bool ok, String message) {
  if (!ok) throw StateError(message);
}

class _Synthetic extends FixtureNovelModel implements ChapterExtractor {
  final calls = <int>[], summaries = <String>[];
  int writeBytes = 0, readBytes = 0, extractBytes = 0, selections = 0;
  late Json last;
  @override
  Future<KnowledgeSelection> selectKnowledge(
    Json directory,
    String instruction,
  ) async {
    selections++;
    return KnowledgeSelection([]);
  }

  @override
  Future<ModelDraft> write(
    Json context,
    String instruction, {
    bool edit = false,
  }) async {
    last = context;
    writeBytes = bytes(context);
    readBytes = bytes(context['acceptedChapters']);
    return ModelDraft('来客', edit ? '客舟' : '客船驶过岸边的渡口。' * 200);
  }

  @override
  Future<List<Occurrence>> extractChapter(ChapterInput c) async {
    calls.add(c.number);
    extractBytes = bytes(c.toJson());
    return [
      Occurrence.fromJson({
        'subject': '第${c.number}章',
        'property': '章节事件',
        'value': '客船经过渡口',
        'operation': 'set',
        'observer': null,
        'actors': [],
        'dependencies': [],
        'evidence': {'start': 0, 'end': 10, 'text': c.body.substring(0, 10)},
      }),
    ];
  }

  @override
  Future<String> summarize(String kind, List<String> inputs) async {
    summaries.add(kind);
    if (kind == 'blurb') {
      check(
        inputs.length == 1 && inputs.single.startsWith('book-'),
        'blurb reads',
      );
    }
    return '$kind-摘要${summaries.length}';
  }
}

// JSON encoding all user-table rows counts every object once. Measure the
// full legacy projection separately; the comparison must not hide metadata.
int logical(Database sql) {
  final all = <String, List<List<Object?>>>{};
  for (final row in sql.select(
    "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name",
  )) {
    final name = row['name'] as String;
    all[name] = [
      for (final r in sql.select('SELECT * FROM "$name"')) r.values.toList(),
    ];
  }
  return bytes(all);
}

Future<void> main(List<String> args) async {
  const w = 'work-a';
  final site = args.contains('--author') ? AuthorSite.create() : null;
  final root = site != null
      ? Directory('.local/${site.token}')
      : (Directory(
          '.local/s8',
        )..createSync(recursive: true)).createTempSync('bench-');
  final model = _Synthetic();
  late Database sql;
  SqliteLibrary open() =>
      site?.open(onOpen: (s) => sql = s) ??
      SqliteLibrary.open(root, onOpen: (s) => sql = s);
  var store = open();
  var service = LibraryService(store, model: model);
  final token = base64UrlEncode(
    List.generate(32, (_) => Random.secure().nextInt(256)),
  );
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final client = HttpClient()..findProxy = (_) => 'DIRECT';
  final router = GenkitRouter();
  server.listen(
    (r) => unawaited(
      handleLocalRequest(
        r,
        router: router,
        origin: 'http://localhost:4300',
        token: token,
        snapshot: service.snapshot,
        snapshotPath: '/libraryWorkspace',
        scoped: (req) => handleScoped(req, store, service),
      ),
    ),
  );
  var serial = 0;
  final wal = File('${root.path}/${SqliteLibrary.fileName}-wal');
  int walSize() => wal.existsSync() ? wal.lengthSync() : 0;
  int disk() => Directory(
    '${root.path}/store-v3',
  ).listSync().whereType<File>().fold(0, (sum, f) => sum + f.lengthSync());
  Future<Json> request(String path, [LibraryCommand? c]) async {
    final sw = Stopwatch()..start();
    final before = walSize();
    final req = await client.openUrl(
      c == null ? 'GET' : 'POST',
      Uri.parse('http://127.0.0.1:${server.port}/v3/$path'),
    );
    req.headers.set('authorization', 'Bearer $token');
    if (c != null) {
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(c.toV3()));
    }
    final res = await req.close();
    final raw = await utf8.decoder.bind(res).join();
    final data = jsonDecode(raw) as Json;
    check(
      res.statusCode == 200 && data['revision'] == store.revision,
      '$path: $raw',
    );
    if (c != null) {
      check(
        data['requestId'] == c.requestId && data['reused'] == false,
        'bad receipt',
      );
    }
    sw.stop();
    return {
      'bytes': utf8.encode(raw).length,
      'ms': sw.elapsedMicroseconds / 1000,
      'walGrowth': walSize() - before,
    };
  }

  Future<Json> act(String op, [Json payload = const {}]) => request(
    'action',
    command(
      'test-${++serial}',
      store.revision,
      op,
      payload,
      target: CommandTarget.work(w),
    ),
  );
  try {
    await request('action', createWork());
    var fragments = 0;
    for (int n = 1; n <= 101; n++) {
      await act('proposeChapter', {'instruction': '续写'});
      final parts = model.last['acceptedChapters'] as List;
      check(
        parts.length == (n == 1 ? 0 : 1) &&
            parts.every((p) => p['number'] == n - 1 && p['body'].length == 800),
        'unexpected chapter read',
      );
      fragments += n == 1 ? 0 : 800;
      await act('acceptProposal', {'proposalId': 'proposal-${store.revision}'});
      final post = await act('rebuildMemory');
      check(
        model.calls.length == n && model.calls.last == n,
        'unexpected extraction',
      );
      if (![10, 25, 50, 75, 100, 101].contains(n)) continue;
      final index = await request('index');
      final onDisk = disk();
      final logicalBytes = logical(sql);
      final view = await store.load();
      final work = view.work(w);
      check(
        work.chapters.length == n &&
            work.proposals.length == n &&
            work.memories.length == n,
        'lost history',
      );
      final fullCopies = work.proposals
          .expand((p) => p.proposal.context['acceptedChapters'] as List)
          .where((part) => part['body'].length >= 2000)
          .length;
      check(fullCopies == 0, 'proposal duplicated a complete chapter');
      final projection = bytes(view.toJson());
      sql.execute('PRAGMA wal_checkpoint(TRUNCATE)');
      stdout.writeln(
        jsonEncode({
          'chapters': n,
          'textBytes': utf8
              .encode(work.chapters.map((c) => c.body).join())
              .length,
          'logicalBytes': logicalBytes,
          'compatibilityBytes': projection,
          'diskWithWal': onDisk,
          'diskAfterCheckpoint': disk(),
          'fullCopies': fullCopies,
          'fragmentChars': fragments,
          'writeContextBytes': model.writeBytes,
          'chapterArrayBytes': model.readBytes,
          'extractInputBytes': model.extractBytes,
          'extractions': model.calls.length,
          'selections': model.selections,
          'rebuildPost': post,
          'indexGet': index,
        }),
      );
      if (n == 100) check(logicalBytes < 33326810, '100 chapter budget');
    }
    store.close();
    final sw = Stopwatch()..start();
    store = open();
    service = LibraryService(store, model: model);
    await service.initialize();
    final out = <String, dynamic>{'reopenMs': sw.elapsedMicroseconds / 1000};
    final ch = store.index()['works'].single['chapters'][1];
    out['chapterGet'] = await request(
      "chapter?work=$w&chapter=${ch['id']}&version=${ch['head']}",
    );
    out['proposalGet'] = await request('proposal?work=$w&id=proposal-299');
    out['query'] = await request('point?work=$w&until=2');
    await act('proposeEdit', {
      'chapterId': ch['id'],
      'start': 0,
      'end': 2,
      'instruction': '改一个词',
    });
    final p = store.proposal(w, 'proposal-${store.revision}').proposal;
    final fragment = model.last['acceptedChapters'].single;
    check(
      fragment['number'] == 2 && fragment['body'].length == 402,
      'edit read',
    );
    out['editFragment'] = fragment['body'].length;
    await act('rejectProposal', {'proposalId': p.id});
    final tree = SummaryScope.parse(store.summaries(w));
    Future<void> derive(String kind, String source) async {
      await store.derive({
        'kind': kind,
        'work': w,
        'source': source,
        'until': null,
      }, model);
    }

    for (final s in tree.values) {
      await derive('summary', s.source);
    }
    final prior = model.summaries.length;
    await derive('blurb', tree.values.last.source);
    out['summaryBuildCalls'] = prior;
    out['blurbCalls'] = model.summaries.skip(prior).toList();
    await request('action', createLibrary(store.revision));
    await request('action', saveDocument(store.revision));
    final doc = saveDocument(
      store.revision,
      requestId: 'metadata',
      previous: 'v1',
      versionId: 'v2',
    );
    sql.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    out['descriptionPost'] = await request(
      'action',
      command(doc.requestId, store.revision, doc.operation, {
        ...doc.payload,
        'version': {...doc.payload['version'] as Json, 'description': '渡口线索'},
      }, target: doc.target),
    );
    final old = store.body(w, ch['id'], ch['head']);
    sql.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    out['wordPost'] = await act('saveChapter', {
      'chapterId': ch['id'],
      'body': old.replaceRange(52, 54, '经过'),
    });
    check(model.calls.length == 101 && store.covered(w) == 1, 'save did work');
    out['replayPost'] = await act('rebuildMemory');
    out['reextracted'] = model.calls.skip(101).toList();
    out['reviews'] = store.impacts(w)['reviews'].length;
    check(
      model.calls.length == 102 && model.calls.last == 2 && out['reviews'] == 0,
      'unrelated re-extraction',
    );
    stdout.writeln(jsonEncode({'local': out}));
  } finally {
    client.close(force: true);
    await server.close(force: true);
    store.close();
    root.deleteSync(recursive: true);
  }
}
