import 'dart:convert';
import 'dart:io';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import '../tool/s1_baseline.dart' as s1;
import 'support/library_commands.dart';
import 'support/library_server.dart';

void main() {
  late Directory root;
  late SqliteLibrary store;
  late LibraryService service;
  late Database sql;
  setUp(() {
    root = Directory.systemTemp.createTempSync('s2-');
  });
  tearDown(() => root.deleteSync(recursive: true));

  test('仅写入配置也阻止格式 2 回退，保留原件、备份和配置版本', () async {
    await s1.fixture(false, output: root);
    final file = File(
      '${root.path}/legacy.json',
    ).renameSync('${root.path}/library-workspace.json');
    final bytes = file.readAsBytesSync();
    final store = SqliteLibrary.open(root);
    final revision = store.revision;
    store.changeSettings(
      SettingsChange.fromJson({
        'action': 'setWork',
        'requestId': 'settings',
        'expectedConfigRevision': 0,
        'work': 'work-a',
        'overrides': {
          'roles': {
            'write': {'temperature': 0.5},
          },
        },
      }),
      null,
    );
    store.close();
    expect(() => SqliteLibrary.rollback(root), throwsFormatException);
    expect(file.readAsBytesSync(), bytes);
    expect(
      File('${root.path}/store-v3/format2.backup').readAsBytesSync(),
      bytes,
    );
    final reopened = SqliteLibrary.open(root);
    expect(reopened.modelSettings(null).revision, 1);
    expect(reopened.revision, revision);
    reopened.close();
  });

  for (final extended in [false, true]) {
    test('格式 2（扩展 $extended）迁移中断和校验失败保留原文，重试逐项相等且可回退', () async {
      await s1.fixture(extended, output: root);
      final file = File(
        '${root.path}/${extended ? "extended" : "legacy"}.json',
      ).renameSync('${root.path}/library-workspace.json');
      final bytes = file.readAsBytesSync();
      final original = jsonDecode(utf8.decode(bytes));
      expect(
        () => SqliteLibrary.open(
          root,
          beforeVerify: (_) => throw StateError('stop'),
        ),
        throwsStateError,
      );
      expect(
        () => SqliteLibrary.open(
          root,
          beforeVerify: (stage) {
            final db = sqlite3.open('${stage.path}/library.sqlite');
            db.execute("UPDATE works SET title='篡改'");
            db.dispose();
          },
        ),
        throwsFormatException,
      );
      expect(file.readAsBytesSync(), bytes);
      expect(Directory('${root.path}/store-v3').existsSync(), isFalse);
      for (var i = 0; i < 2; i++) {
        final migrated = SqliteLibrary.open(root);
        expect((await migrated.load()).toJson(), original);
        expect(migrated.index()['works'][0]['memoryId'], isNull);
        expect(
          (await LibraryService(
            migrated,
          ).executeChange(createWork()))['reused'],
          isTrue,
        );
        migrated.close();
      }
      final backup = File('${root.path}/store-v3/format2.backup');
      expect(backup.readAsBytesSync(), bytes);
      SqliteLibrary.rollback(root);
      expect(
        (await (await FileLibraryRepository.open(file.path)).load()).toJson(),
        original,
      );
      final reopened = SqliteLibrary.open(root);
      await LibraryService(
        reopened,
      ).executeChange(createWork(reopened.revision, 'new'));
      reopened.close();
      expect(() => SqliteLibrary.rollback(root), throwsFormatException);
      expect(file.readAsBytesSync(), bytes);
    });
  }

  Future<Json> act(String operation, [Json payload = const {}]) =>
      service.executeChange(
        command(
          'id-${store.revision}',
          store.revision,
          operation,
          payload,
          target: CommandTarget.work('work-a'),
        ),
      );
  Future<void> setupWork() async {
    store = SqliteLibrary.open(root, onOpen: (db) => sql = db);
    addTearDown(() => store.close());
    service = LibraryService(store, model: FixtureNovelModel());
    await service.executeChange(createWork());
    await service.executeChange(createLibrary());
    await service.executeChange(saveDocument(2));
    await act('setKnowledgeLinks', {
      'links': [
        {
          'libraryId': 'library-a',
          'versions': {'doc-a': 'v1'},
        },
      ],
    });
    await act('createChapter', {'chapterId': 'c', 'title': '来信'});
    await act('saveChapter', {'chapterId': 'c', 'body': '雨夜。\n已拆信。🚢'});
    await act('rebuildMemory');
  }

  test('同源提案共享正文对象，正文、资料与采用改变后仍可还原输入，过期接受冲突', () async {
    await setupWork();
    for (var i = 0; i < 2; i++) {
      await act('proposeEdit', {
        'instruction': '改写',
        'chapterId': 'c',
        'start': 4,
        'end': 7,
      });
    }
    final old = (await store.load()).works.single.proposals;
    expect(old.length, 2);
    expect(store.index()['works'][0]['proposals'][0], isNot(contains('body')));
    final ids = old.map((p) => p.proposal.id).toList();
    expect(old.first.proposal.context['memory'], isNotNull);
    expect(old.first.proposal.context['knowledgeDocuments'], isNotEmpty);
    expect(
      sql
          .select("SELECT * FROM objects WHERE content LIKE '%已拆信。🚢%'")
          .where((e) => e['content'] == '雨夜。\n已拆信。🚢')
          .length,
      1,
    );
    for (final row in sql.select(
      'SELECT content FROM objects JOIN proposals ON hash=root',
    )) {
      expect(row['content'], isNot(contains('雨夜')));
      expect(row['content'], isNot(contains('正文保持原样')));
    }
    await act('saveChapter', {'chapterId': 'c', 'body': '未拆信。'});
    await service.executeChange(
      saveDocument(
        store.revision,
        requestId: 'second',
        versionId: 'v2',
        previous: 'v1',
        body: '新的资料',
      ),
    );
    await act('setKnowledgeLinks', {
      'links': [
        {
          'libraryId': 'library-a',
          'versions': {'doc-a': 'v2'},
        },
      ],
    });
    store.close();
    store = SqliteLibrary.open(root);
    service = LibraryService(store);
    for (final item in old) {
      final id = item.proposal.id;
      expect(store.proposal('work-a', id).toJson(), item.toJson());
      expect(store.preview('work-a', id)['before'], '雨夜。\n已拆信。🚢');
      expect(store.preview('work-a', id)['after'], item.proposal.body);
      await expectLater(
        act('acceptProposal', {'proposalId': id}),
        throwsA(
          isA<LibraryFailure>().having(
            (e) => e.code,
            'code',
            'version_conflict',
          ),
        ),
      );
    }
    await act('rejectProposal', {'proposalId': ids.first});
    expect(store.proposal('work-a', ids.first).proposal.status, 'rejected');
    expect(jsonEncode(store.index()), isNot(contains('已拆信')));
  });

  test('恢复只移动指针，复查阻止续写，新版从恢复点追加，重放不重复任务', () async {
    await setupWork();
    await act('createChapter', {'chapterId': 'd', 'title': '次日'});
    await act('saveChapter', {'chapterId': 'd', 'body': '翌日'});
    await act('rebuildMemory');
    await act('proposeChapter', {'instruction': '继续'});
    final p = (await store.load()).works.single.proposals.single.proposal;
    await act('saveChapter', {'chapterId': 'c', 'body': '未拆信。'});
    expect(store.index()['works'][0]['memoryId'], isNull);
    final accept = {'proposalId': p.id};
    await expectLater(
      act('acceptProposal', accept),
      throwsA(
        isA<LibraryFailure>().having((e) => e.code, 'code', 'version_conflict'),
      ),
    );
    await act('restoreVersion', {'chapterId': 'c', 'versionId': 'version-6'});
    await expectLater(
      act('acceptProposal', accept),
      throwsA(
        isA<LibraryFailure>().having((e) => e.code, 'code', 'review_required'),
      ),
    );
    await act('confirmReview', {'chapterId': 'd'});
    final request = command(
      'accept',
      store.revision,
      'acceptProposal',
      accept,
      target: CommandTarget.work('work-a'),
    );
    await service.executeChange(request);
    expect((await service.executeChange(request))['reused'], true);
    expect(store.proposal('work-a', p.id).proposal.status, 'accepted');
    await act('saveChapter', {'chapterId': 'c', 'body': '后来。'});
    expect(
      sql
          .select(
            "SELECT parent FROM versions WHERE chapter='c' ORDER BY seq DESC LIMIT 1",
          )
          .single['parent'],
      'version-6',
    );
    expect((await store.load()).works.single.chapters[1].body, '翌日');
    expect(sql.select("SELECT * FROM events WHERE request='accept'").length, 1);
    expect(sql.select("SELECT * FROM tasks WHERE status='pending'").length, 1);
  });

  test('故障回滚、同 ID 异内容、两端竞争和无关历史损坏', () async {
    await setupWork();
    LibraryCommand edit(String id, String text) => command(
      id,
      7,
      'saveChapter',
      {'chapterId': 'c', 'body': text},
      target: CommandTarget.work('work-a'),
    );
    final request = edit('save', '新');
    final before = (await store.load()).toJson();
    sql.execute(
      "CREATE TRIGGER abort_write BEFORE INSERT ON receipts BEGIN SELECT RAISE(ABORT,'fail'); END",
    );
    await expectLater(
      service.executeChange(request),
      throwsA(isA<SqliteException>()),
    );
    expect((await store.load()).toJson(), before);
    expect(sql.select('SELECT 1 FROM tasks WHERE revision=8'), isEmpty);
    sql.execute('DROP TRIGGER abort_write');
    final winner = service.executeChange(request);
    await expectLater(
      service.executeChange(edit('other', '旧')),
      throwsA(isA<LibraryFailure>()),
    );
    await winner;
    expect((await service.executeChange(request))['reused'], true);
    await expectLater(
      service.executeChange(edit('save', '篡改')),
      throwsA(isA<LibraryFailure>()),
    );
    sql.execute(
      "UPDATE objects SET content='损坏' WHERE hash=(SELECT hash FROM versions WHERE id='version-6')",
    );
    expect(store.index()['works'], isNotEmpty);
    expect(store.body('work-a', 'c', 'version-8'), '新');
    await service.executeChange(
      saveDocument(8, requestId: 'next', versionId: 'v2', previous: 'v1'),
    );
    expect(
      () => store.body('work-a', 'c', 'version-6'),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('work-a / c / version-6'),
        ),
      ),
    );
    await expectLater(
      act('restoreVersion', {'chapterId': 'c', 'versionId': 'version-6'}),
      throwsFormatException,
    );
    expect(store.revision, 9);
    sql.execute('PRAGMA foreign_keys=OFF');
    sql.execute(
      "DELETE FROM objects WHERE hash=(SELECT hash FROM versions WHERE id='version-8')",
    );
    expect(() => store.body('work-a', 'c', 'version-8'), throwsFormatException);
    await expectLater(
      act('saveChapter', {'chapterId': 'c', 'body': '禁止覆盖'}),
      throwsFormatException,
    );
    expect(store.revision, 9);
  });

  test('鉴权后 v3 目录、章节、回执与 v2 重试共用请求身份', () async {
    final server = await LibraryAgentProcess.start(root);
    addTearDown(server.stop);
    expect((await server.request('/v3/index', authenticated: false)).$1, 401);
    expect(
      (await server.request('/v3/action', body: createWork().toJson())).$1,
      400,
    );
    await server.execute(createWork());
    await server.execute(
      command('new', 1, 'createChapter', {
        'chapterId': 'c',
        'title': '章节',
      }, target: CommandTarget.work('work-a')),
    );
    final save = command('save', 2, 'saveChapter', {
      'chapterId': 'c',
      'body': '不可回传的正文',
    }, target: CommandTarget.work('work-a'));
    final ack = await server.request('/v3/action', body: save.toV3());
    expect(ack.$1, 200);
    expect(ack.$2['receipt']['fingerprint'], save.fingerprint);
    expect(ack.$2['change']['versionId'], 'version-3');
    expect(ack.$2['change']['chapterId'], 'c');
    expect(ack.$2.containsKey('workspace'), isFalse);
    expect(
      (await server.request('/v3/receipt?id=save')).$2['receipt'],
      ack.$2['receipt'],
    );
    expect((await server.execute(save))['reused'], true);
    expect(
      jsonEncode((await server.request('/v3/index')).$2),
      isNot(contains('不可回传')),
    );
    expect(
      (await server.request(
        '/v3/chapter?work=work-a&chapter=c&version=version-3',
      )).$2['body'],
      '不可回传的正文',
    );
    expect(
      (await server.request(
        '/v3/chapter?work=work-b&chapter=c&version=version-3',
      )).$1,
      400,
    );
  });
}
