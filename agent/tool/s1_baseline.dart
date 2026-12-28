// Reproduce the original synthetic workload and export two format-2 fixtures.
// Run from the workspace root. No user database, model key or Genkit dev UI.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:genkit/genkit.dart';
import 'package:genkit/io.dart';
import 'package:novel_agent/novel_agent.dart';
import 'package:novel_agent/src/local_http.dart';
import 'package:novel_contracts/novel_contracts.dart';

import '../test/support/library_commands.dart';

final _base = Directory('.local/s1');
int bytes(Object value) => utf8.encode(jsonEncode(value)).length;

class _Synthetic extends FixtureNovelModel {
  int inputBytes = 0;
  @override
  Future<ModelDraft> write(
    Json context,
    String instruction, {
    bool edit = false,
  }) async {
    inputBytes = bytes(context);
    return ModelDraft('来客', '客船驶过岸边的渡口。' * 200);
  }

  @override
  Future<List<StoryFact>> extract(Workspace workspace) async => [
    for (final c in workspace.chapters)
      StoryFact(
        text: '客船经过渡口',
        chapterId: c.id,
        versionId: c.head,
        evidence: c.body.substring(0, 10),
      ),
  ];
}

Future<Json> probe(
  LibraryWorkspace before,
  LibraryCommand request,
  LibraryWorkspace expected,
) async {
  final dir = await _base.createTemp('baseline-');
  final file = File('${dir.path}/library-workspace.json');
  await file.writeAsString(jsonEncode(before.toJson()), flush: true);
  final repo = await FileLibraryRepository.open(file.path);
  final service = LibraryService(repo, model: _Synthetic());
  await service.initialize();
  final runtime = LibraryRuntime(Genkit(isDevEnv: false, plugins: []), service);
  final router = GenkitRouter()..addAction(runtime.action);
  final token = base64UrlEncode(
    List.generate(32, (_) => Random.secure().nextInt(256)),
  );
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final client = HttpClient()..findProxy = (_) => 'DIRECT';
  server.listen(
    (r) => unawaited(
      handleLocalRequest(
        r,
        router: router,
        snapshot: service.snapshot,
        snapshotPath: '/libraryWorkspace',
        origin: 'http://localhost:4300',
        token: token,
      ),
    ),
  );
  Future<int> transfer(bool write) async {
    final uri = Uri.http(
      '127.0.0.1:${server.port}',
      write ? '/libraryAction' : '/libraryWorkspace',
    );
    final r = await client.openUrl(write ? 'POST' : 'GET', uri);
    r.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    if (write) {
      r.headers.contentType = ContentType.json;
      r.write(jsonEncode({'data': request.toJson()}));
    }
    final response = await r.close();
    final raw = await utf8.decoder.bind(response).join();
    if (response.statusCode != 200) {
      throw StateError('HTTP ${response.statusCode}');
    }
    final parsed = jsonDecode(raw);
    final snapshot = (write ? parsed['result'] : parsed)['workspace'];
    if (jsonEncode(snapshot) != jsonEncode(expected.toJson())) {
      throw StateError('HTTP mismatch');
    }
    return utf8.encode(raw).length;
  }

  try {
    final watch = Stopwatch()..start();
    final post = await transfer(true);
    watch.stop();
    final get = await transfer(false);
    if (jsonEncode((await repo.load()).toJson()) !=
        jsonEncode(expected.toJson())) {
      throw StateError('disk mismatch');
    }
    return {
      'diskBytes': await file.length(),
      'postBytes': post,
      'getBytes': get,
      'postWithDecodeAndCheckMs': watch.elapsedMicroseconds / 1000,
    };
  } finally {
    client.close(force: true);
    await server.close(force: true);
    await dir.delete(recursive: true);
  }
}

Future<void> fixture(bool extended, {Directory? output}) async {
  final repo = InMemoryLibraryRepository();
  final service = LibraryService(repo, model: FixtureNovelModel());
  Future<Json> apply(String op, Json payload, CommandTarget target) {
    final rev = repo.workspace.revision;
    return service.execute(
      command('op-$rev', rev, op, payload, target: target),
    );
  }

  await service.execute(createWork());
  await service.execute(createWork(1, 'work-b'));
  await service.execute(createLibrary(2));
  await service.execute(saveDocument(3));
  final update = saveDocument(
    4,
    requestId: 'save-v2',
    versionId: 'v2',
    previous: 'v1',
    body: '新版人物设定',
  );
  final payload = jsonDecode(jsonEncode(update.payload)) as Json;
  if (extended) {
    payload['version'].addAll({
      'description': '人物登场时使用',
      'tags': ['人物'],
      'alwaysRead': true,
    });
  }
  await apply('saveDocument', payload, update.target);
  for (final w in ['work-a', 'work-b']) {
    final target = CommandTarget.work(w);
    await apply('setKnowledgeLinks', {
      'links': [
        LibraryLink(
          libraryId: 'library-a',
          versions: {'doc-a': w == 'work-a' ? 'v1' : 'v2'},
        ).toJson(),
      ],
    }, target);
    await apply('createChapter', {'chapterId': 'ch', 'title': '来客'}, target);
    for (final body in ['来客敲门。', '来客在$w敲门。']) {
      await apply('saveChapter', {'chapterId': 'ch', 'body': body}, target);
    }
    await apply('rebuildMemory', {}, target);
    await apply('proposeChapter', {'instruction': '续写'}, target);
    await apply('rejectProposal', {
      'proposalId': repo.workspace.work(w).proposals.single.proposal.id,
    }, target);
    await apply('createDiscussion', {
      'id': 'chat',
      'title': '来客',
      'chapterId': 'ch',
    }, target);
    for (var i = 1; i <= 3; i++) {
      await apply('sendDiscussionMessage', {
        'messageId': 'm$i',
        'body': '讨论第$i轮',
      }, CommandTarget.discussion(workId: w, discussionId: 'chat'));
    }
  }
  final rev = repo.workspace.revision;
  await LibraryService(repo).execute(
    command(
      'interrupt',
      rev,
      'sendDiscussionMessage',
      {'messageId': 'm4', 'body': '中断测试'},
      target: CommandTarget.discussion(workId: 'work-a', discussionId: 'chat'),
    ),
  );
  final data = jsonDecode(jsonEncode(repo.workspace.toJson())) as Json;
  data['works'][0]['discussions'][0]['turns'].last['errorCode'] = 'interrupted';
  if (!extended) {
    for (final work in data['works']) {
      for (final turn in work['discussions'][0]['turns']) {
        turn.remove('readDocuments');
      }
      work['proposals'][0]['proposal']['context']
        ..remove('knowledgeCatalog')
        ..remove('readDocuments');
    }
  }
  final validated = LibraryWorkspace.fromJson(data);
  final name = extended ? 'extended' : 'legacy';
  await File(
    '${(output ?? _base).path}/$name.json',
  ).writeAsString(jsonEncode(validated.toJson()));
}

Future<void> main() async {
  await _base.create(recursive: true);
  await fixture(false);
  await fixture(true);
  final repo = InMemoryLibraryRepository();
  final model = _Synthetic();
  final service = LibraryService(repo, model: model);
  await service.execute(createWork());
  var i = 0;
  LibraryCommand next(String op, Json data) => command(
    'test-${++i}',
    repo.workspace.revision,
    op,
    data,
    target: CommandTarget.work('work-a'),
  );
  NovelWork work() => repo.workspace.work('work-a');
  for (int k = 1; k <= 100; k++) {
    await service.execute(next('proposeChapter', {'instruction': '续写'}));
    await service.execute(
      next('acceptProposal', {'proposalId': work().proposals.last.proposal.id}),
    );
    final before = repo.workspace;
    final request = next('rebuildMemory', {});
    await service.execute(request);
    if (![10, 25, 50, 75, 100].contains(k)) continue;
    final text = work().chapters.map((c) => c.body).join();
    final prev = work().proposals.fold<int>(
      0,
      (s, p) =>
          s +
          (p.proposal.context['acceptedChapters'] as List).fold<int>(
            0,
            (x, c) => x + (c['body'] as String).length,
          ),
    );
    stdout.writeln(
      jsonEncode({
        'chapters': k,
        'textBytes': utf8.encode(text).length,
        'snapshotBytes': bytes(repo.workspace.toJson()),
        'copiedChars': prev,
        'writeContextBytes': model.inputBytes,
        'memoryChaptersBytes': bytes(
          writingContext(before.workView('work-a'))['acceptedChapters'],
        ),
        ...await probe(before, request, repo.workspace),
      }),
    );
  }
}
