import 'dart:convert';
import 'dart:io';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';
import '../../story_test.dart' show RecordingModel;
import '../../support/library_commands.dart';

const original = '🌙门外响起两短一长。她没有动。';
const w = 'work-a';
Future<void> seed(SqliteLibrary db) async {
  final service = LibraryService(db);
  await service.executeChange(createWork());
  for (final i in [1, 2, 3]) {
    for (final op in ['createChapter', 'saveChapter']) {
      await service.executeChange(
        command('$op-$i', db.revision, op, {
          'chapterId': 'c$i',
          if (op == 'createChapter')
            'title': '夜色'
          else
            'body': i == 2 ? original : '两短一长，只有哥哥这么敲门。',
        }, target: CommandTarget.work(w)),
      );
    }
  }
}

void main() {
  late AuthorSite site;
  late SqliteLibrary db;
  late Database sql;
  int seq = 0;
  void open() {
    db = site.open(onOpen: (v) => sql = v);
  }

  setUp(() async {
    site = AuthorSite.create();
    open();
    await seed(db);
  });
  tearDown(() => db.close());
  AuthorRequest req(String op, [Json data = const {}, String? id]) =>
      AuthorRequest.fromJson({
        'work': w,
        'id': id ?? 'q-${++seq}',
        'revision': db.revision,
        'op': op,
        if (op == 'start') ...{
          'chapter': 'c2',
          'version': 'version-5',
          'start': 2,
          'end': 11,
          'grants': ['read', 'edit', 'delegate', 'draft'],
          'text': '查证伏笔，写两版',
        } else if (!['enable', 'disable'].contains(op)) ...{
          'root': 'g',
          'control': 1,
        },
        ...data,
      });
  Future<Json> start([Json data = const {}]) =>
      db.author(req('start', data, 'g'));
  Json view() => db.authorView(w)['goals'].first;
  List getDrafts() => view()['drafts'];
  AuthorRequest register([int index = 0]) =>
      req('register', {'round': 1, 'draft': getDrafts()[index]['id']});
  LibraryCommand decision(String id, {bool reject = false}) => command(
    'decide-${++seq}',
    db.revision,
    reject ? 'rejectProposal' : 'acceptProposal',
    {'proposalId': id},
    target: CommandTarget.work(w),
  );
  Future<Json> execute(LibraryCommand c) => LibraryService(db).executeChange(c);
  test('A、B 并存，登记与接受分别原号重放，恢复保留历史', () async {
    await start();
    expect(getDrafts(), hasLength(2), reason: view().toString());
    expect(db.revision, 7);
    final q = register(1);
    final r = await db.author(q);
    expect(db.revision, 8);
    expect((await db.load()).work(w).chapters[1].body, original);
    final a = decision(r['proposal']);
    await execute(a);
    db.close();
    open();
    expect(await db.author(q), r);
    expect((await execute(a))['reused'], true);
    expect(db.revision, 9);
    final saved = (await db.load()).work(w);
    expect(
      saved.chapters[1].body,
      original.replaceRange(2, 11, getDrafts().last['fragment']),
    );
    expect(saved.chapters.last.needsReview, true);
    await execute(
      command('restore', 9, 'restoreVersion', {
        'chapterId': 'c2',
        'versionId': 'version-5',
      }, target: CommandTarget.work(w)),
    );
    expect((await db.load()).work(w).chapters[1].body, original);
    expect(db.body(w, 'c2', 'version-9'), saved.chapters[1].body);
  });
  for (final op in [
    'revoke',
    'correct',
    'cancel',
    'retry',
    'stop',
    'reselect',
  ]) {
    test('$op 在 r8 使登记失效，仍允许拒绝', () async {
      await start();
      final reg = register();
      final id = (await db.author(reg))['proposal'];
      final accept = decision(id);
      final control = req(op, {
        if (op == 'correct') 'text': '允许猜到',
        if (['retry', 'cancel'].contains(op)) 'session': 'g',
      });
      await db.author(control);
      expect(db.revision, 8);
      expect((await db.author(reg))['proposal'], id);
      await expectLater(execute(accept), throwsA(isA<LibraryFailure>()));
      await execute(decision(id, reject: true));
      expect(db.proposal(w, id).proposal.status, 'rejected');
      expect((await db.load()).work(w).chapters[1].body, original);
    });
  }
  test('两条候选争同一轮，收权后原请求不能换稿', () async {
    await start();
    final one = register(), two = register(1);
    final results = await Future.wait(
      [one, two].map((q) async {
        try {
          await db.author(q);
          return true;
        } on LibraryFailure {
          return false;
        }
      }),
    );
    expect(results.where((v) => v), hasLength(1));
    await expectLater(
      db.author(AuthorRequest.fromJson({...two.data, 'id': one.id})),
      throwsA(isA<LibraryFailure>()),
    );
    expect((await db.load()).work(w).proposals, hasLength(1));
  });
  test('授权取消发生在模型等待期间，迟到只记账', () async {
    final pending = start();
    await db.author(req('stop'));
    await pending;
    expect(getDrafts(), isEmpty);
    expect(view()['sessions'].single['state'], 'cancelled');
  });
  test('未拆代理对才允许受理，拒绝夹带正文或越权字段', () async {
    await expectLater(start({'start': 1}), throwsFormatException);
    expect(() => req('start', {'body': '整章'}), throwsFormatException);
    expect(db.authorView(w)['goals'], isEmpty);
  });
  test('已接受的稿不被事后撤权撤销，记忆从改动章失效，恢复匹配节点', () async {
    final model = RecordingModel();
    await LibraryService(db, model: model).executeChange(
      command('mem', 7, 'rebuildMemory', {}, target: CommandTarget.work(w)),
    );
    expect(db.covered(w), 3);
    await start();
    final id = (await db.author(register()))['proposal'];
    expect(db.covered(w), 3);
    final a = decision(id);
    await execute(a);
    expect(db.covered(w), 1);
    await db.author(req('revoke'));
    expect((await execute(a))['reused'], true);
    expect(db.covered(w), 1);
    await execute(
      command('restore', db.revision, 'restoreVersion', {
        'chapterId': 'c2',
        'versionId': 'version-5',
      }, target: CommandTarget.work(w)),
    );
    expect(db.covered(w), 3);
    expect(model.calls, hasLength(3));
  });
  test('直接路径与按需委派可分开取消，重复补充不重复派发', () async {
    await start({'text': '只缩句'});
    final extra = req('add', {'text': '独立盲读'});
    await db.author(extra);
    await db.author(extra);
    final sessions = view()['sessions'];
    expect(sessions.length, 2);
    expect(sessions.last['log']['actions'], isEmpty);
    expect(sessions.first['log']['observations'].length, 1);
    await db.author(req('cancel', {'session': extra.id}));
    expect(getDrafts().last['valid'], false);
    expect(getDrafts().first['valid'], true);
    await db.author(register());
  });
  test('其他作品修订刷新后可登记，同作品手改再恢复不能复活旧稿', () async {
    await start();
    await execute(createWork(db.revision, 'other'));
    final id = (await db.author(register()))['proposal'];
    for (final op in ['saveChapter', 'restoreVersion']) {
      await execute(
        command(op, db.revision, op, {
          'chapterId': 'c1',
          if (op == 'saveChapter') 'body': '改动' else 'versionId': 'version-3',
        }, target: CommandTarget.work(w)),
      );
      await expectLater(execute(decision(id)), throwsA(isA<LibraryFailure>()));
    }
    expect(db.authorView('other')['goals'], isEmpty);
  });
  test('来源清单随规划与摘要变化失效，不依赖作品修订', () async {
    await start();
    sql.execute("INSERT INTO summary_picks VALUES('work-a','x','pick')");
    await expectLater(db.author(register()), throwsA(isA<LibraryFailure>()));
    expect(db.revision, 7);
  });
  for (final damage in ['missing', 'broken', 'foreign']) {
    test('来源 $damage 时不能接受，拒绝不依赖稿件对象', () async {
      await start();
      final id = (await db.author(register()))['proposal'];
      switch (damage) {
        case 'missing':
          sql.execute('DELETE FROM registration');
        case 'broken':
          sql.execute(
            "UPDATE objects SET content='invalid' WHERE hash IN (SELECT proof FROM manuscripts)",
          );
        case 'foreign':
          sql.execute(
            "UPDATE author_results SET data=json_set(data,'\$.draft','wrong')",
          );
      }
      await expectLater(
        execute(decision(id)),
        throwsA(anyOf(isA<LibraryFailure>(), isA<FormatException>())),
      );
      expect(db.revision, 8);
      await execute(decision(id, reject: true));
      expect(db.revision, 9);
    });
  }
  test('关闭原型阻止受理与登记，待审稿仍由作者决定', () async {
    await start();
    final reg = register(), id = (await db.author(reg))['proposal'];
    await db.author(req('disable', {'epoch': 0}));
    await expectLater(db.author(req('start')), throwsA(isA<LibraryFailure>()));
    await expectLater(db.author(register(1)), throwsA(isA<LibraryFailure>()));
    await execute(decision(id));
    expect(db.proposal(w, id).proposal.status, 'accepted');
    await db.author(req('enable', {'epoch': 1}));
    expect(view()['sessions'].length, 1);
  });
  test('登记事务故障整体回滚，重试只登记一次', () async {
    await start();
    final q = register();
    await expectLater(
      db.author(
        q,
        checkpoint: (point) {
          if (point == 'registering') throw StateError('injected');
        },
      ),
      throwsStateError,
    );
    expect(db.revision, 7);
    expect(db.receipt(q.id), isNull);
    expect((await db.load()).work(w).proposals, isEmpty);
    await db.author(q);
    expect(db.revision, 8);
  });
  test('停服备份独立恢复，补投不重复登记，后续接受仅在原库', () async {
    await start();
    final q = register(), id = (await db.author(q))['proposal'];
    final before = jsonEncode((await db.load()).toJson());
    db.close();
    late AuthorBackup backup;
    try {
      backup = site.backup();
    } finally {
      open();
    }
    await execute(decision(id));
    final copy = backup.restore().open();
    try {
      expect(jsonEncode((await copy.load()).toJson()), before);
      expect((await copy.author(q))['proposal'], id);
      expect(copy.revision, 8);
      expect(copy.authorView(w)['goals'].single['drafts'], hasLength(2));
    } finally {
      copy.close();
    }
    expect(db.revision, 9);
  });
  test('票据身份、路径别名、旧格式在打开前被拒绝', () {
    final other = AuthorSite.create();
    final file = File('.local/${other.token}/store-v3/library.sqlite');
    final alias = File('${file.path}.saved');
    file.renameSync(alias.path);
    Link(file.path).createSync(alias.absolute.path);
    expect(() => other.open(), throwsFormatException);
    expect(
      () => AuthorSite.fromTicket(
        base64Url.encode(utf8.encode(jsonEncode(['../data', 'x', 'x']))),
      ),
      throwsFormatException,
    );
    expect(
      () => SqliteLibrary.open(Directory('.local/${site.token}')),
      throwsFormatException,
    );
  });
  test('备份忙、清单损坏、文件损坏与重复打开均拒绝', () async {
    await start();
    expect(() => site.open(), throwsFormatException);
    expect(() => site.backup(), throwsFormatException);
    db.close();
    final backup = site.backup();
    open();
    final ticket = backup.ticket;
    final dir = jsonDecode(utf8.decode(base64Url.decode(ticket))).first;
    final manifest = File('.local/$dir/manifest.json');
    final copy = File('.local/$dir/library.sqlite');
    copy.writeAsStringSync('damaged', mode: FileMode.append);
    expect(() => AuthorBackup.fromTicket(ticket).restore(), throwsA(anything));
    manifest.writeAsStringSync('{}');
    expect(() => AuthorBackup.fromTicket(ticket), throwsFormatException);
    expect(db.revision, 7);
  });
  test('检查点遇到活动读事务时不发布，解除后可恢复', () async {
    final reader = sqlite3.open('.local/${site.token}/store-v3/library.sqlite');
    reader.execute('BEGIN');
    reader.select('SELECT * FROM state');
    await start();
    db.close();
    try {
      expect(() => site.backup(), throwsFormatException);
    } finally {
      reader.execute('ROLLBACK');
      reader.dispose();
      open();
    }
    expect(getDrafts().length, 2);
  });
  test('重试、补充共用总额，旧尝试不能借重开释放', () async {
    await start();
    for (var i = 0; i < 4; i++) {
      await db.author(req('add', {'text': '再写两版'}));
    }
    await db.author(req('add', {'text': '再写两版'}));
    db.close();
    open();
    await expectLater(
      db.author(req('add', {'text': '重来'})),
      throwsA(isA<LibraryFailure>()),
    );
    final List rows = view()['sessions'];
    expect(
      rows.fold<int>(
        0,
        (total, a) => total + (a['log']['attempts'] as List).length,
      ),
      32,
    );
  });
  test('独立副本的普通提案仍可登记和拒绝，不能改写为动态来源', () async {
    final service = LibraryService(db, model: FixtureNovelModel());
    await service.executeChange(
      command('ordinary', db.revision, 'proposeEdit', {
        'chapterId': 'c2',
        'instruction': '缩短',
        'start': 2,
        'end': 11,
      }, target: CommandTarget.work(w)),
    );
    final proposal = sql.select('SELECT id,kind FROM proposals').single;
    expect(proposal['kind'], 'ordinary');
    expect(
      () => sql.execute("UPDATE proposals SET kind='dynamic'"),
      throwsA(isA<SqliteException>()),
    );
    await execute(decision(proposal['id'], reject: true));
  });

  test('运行旁库不可用，原号回执与完整证据仍可核对', () async {
    await start();
    final q = register();
    final r = await db.author(q);
    final run = jsonDecode(
      sql.select('SELECT ticket FROM sessions').single['ticket'],
    ).first;
    final f = File('.local/$run/events.sqlite');
    final moved = f.renameSync('${f.path}.offline');
    try {
      db.close();
      open();
      expect(await db.author(q), r);
      await execute(decision(r['proposal']));
      expect(db.revision, 9);
    } finally {
      moved.renameSync(f.path);
    }
  });
  test('相同句子只按选段替换；拒绝后新轮次可以另选', () async {
    const body = '🌙门响。门响。';
    await execute(
      command('edit', db.revision, 'saveChapter', {
        'chapterId': 'c2',
        'body': body,
      }, target: CommandTarget.work(w)),
    );
    await start({'start': 5, 'end': 8, 'version': 'version-8'});
    final first = await db.author(register());
    await execute(decision(first['proposal'], reject: true));
    await db.author(req('reselect'));
    final second = await db.author(
      req('register', {
        'control': 2,
        'round': 2,
        'draft': getDrafts().last['id'],
      }),
    );
    await execute(decision(second['proposal']));
    expect((await db.load()).work(w).chapters[1].body, '🌙门响。门外传来轻轻的叩响。');
  });
}
