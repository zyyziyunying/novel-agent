import 'dart:io';
import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';
import 'support/library_commands.dart';
import 'support/library_server.dart';

void main() {
  test('接受简介之前全书摘要被另一页重算，拒绝旧候选并保留作者简介', () async {
    const w = 'work-a';
    final dir = Directory.systemTemp.createTempSync('summary-race-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final db = SqliteLibrary.open(dir);
    addTearDown(db.close);
    final model = FixtureNovelModel();
    final service = LibraryService(db, model: model);
    await service.executeChange(createWork());
    Future<Json> act(String op, Json data) => service.executeChange(
      command(
        'action-${db.revision}',
        db.revision,
        op,
        data,
        target: CommandTarget.work(w),
      ),
    );
    await act('createChapter', {'chapterId': 'c', 'title': '渡口'});
    await act('saveChapter', {'chapterId': 'c', 'body': '渡船到了。'});
    final scopes = SummaryScope.parse(db.summaries(w));
    Json request(String id) => {
      'work': w,
      'source': id,
      'kind': 'summary',
      'until': null,
    };
    for (final id in scopes.keys) {
      await db.derive(request(id), model);
    }
    final root = scopes.keys.last;
    await act('saveBlurb', {'source': root, 'text': '原简介'});
    final revision = db.revision;
    final candidate = await db.derive({
      ...request(root),
      'kind': 'blurb',
    }, model);
    await db.derive({
      ...request(root),
      'requestId': 'other',
      'recompute': true,
    }, model);
    expect(db.revision, revision);
    await expectLater(
      act('saveBlurb', {
        'source': root,
        'summaryProduct': candidate['summaryProduct'],
        'text': candidate['text'],
      }),
      throwsA(
        isA<LibraryFailure>().having((f) => f.code, 'code', 'version_conflict'),
      ),
    );
    expect(db.summaries(w)['blurb'], {'text': '原简介', 'current': false});
    final fresh = await db.derive({...request(root), 'kind': 'blurb'}, model);
    await act('saveBlurb', {
      'source': root,
      'summaryProduct': fresh['summaryProduct'],
      'text': fresh['text'],
    });
    expect(db.summaries(w)['blurb']['current'], true);
  });

  test('派生结果按原 ID 只读核对，作品和游标严格隔离，空缓存查看不生成', () async {
    final dir = Directory.systemTemp.createTempSync('history-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final server = await LibraryAgentProcess.start(dir, fixture: true);
    addTearDown(server.stop);
    const w = 'work-a';
    Future<Json> call(String url, [Json? body]) async {
      final (status, data) = await server.request('/v3/$url', body: body);
      expect(status, 200, reason: data.toString());
      return data;
    }

    await call('action', createWork().toV3());
    await call('action', createWork(1, 'b').toV3());
    await call(
      'action',
      command('create', 2, 'createChapter', {
        'title': '渡口',
        'chapterId': 'c',
      }, target: CommandTarget.work(w)).toV3(),
    );
    await call(
      'action',
      command('save', 3, 'saveChapter', {
        'chapterId': 'c',
        'body': '邮船尚未靠岸。',
      }, target: CommandTarget.work(w)).toV3(),
    );
    final source = (await call('summaries?work=$w'))['nodes'].first['source'];
    final request = <String, dynamic>{
      'work': w,
      'source': source,
      'until': null,
      'kind': 'summary',
    };
    final read = {...request, 'cachedOnly': true};
    expect(
      (await server.request('/v3/derive', body: read)).$2['code'],
      'summary_missing',
    );
    expect((await call('model-history?work=$w'))['records'], isEmpty);
    final first = await call('derive?requestId=one', request);
    final result = await call('model-result?work=$w&request=one');
    expect(result['result']['text'], first['text']);
    expect(result['bindingId'], first['bindingId']);
    expect(
      (await server.request('/v3/model-result?request=one&work=b')).$1,
      400,
    );
    expect(
      (await server.request(
        '/v3/model-history?work=$w',
        authenticated: false,
      )).$1,
      401,
    );
    expect((await call('derive', read))['reused'], true);
    expect((await call('model-history?work=$w'))['records'], hasLength(1));
    for (var i = 0; i < 30; i++) {
      await call('derive?requestId=read-$i', request);
    }
    final page = await call('model-history?work=$w');
    expect(page['records'], hasLength(30));
    expect(page['records'].first.containsKey('request'), false);
    final older = await call("model-history?work=$w&before=${page['before']}");
    expect(older['records'].single['id'], first['bindingId']);
    expect(
      (await server.request(
        "/v3/model-history?work=b&before=${page['before']}",
      )).$1,
      400,
    );
    expect((await call('model-history?work=b'))['records'], isEmpty);
    expect((await call('index'))['revision'], 4);
  });
}
