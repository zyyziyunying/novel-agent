import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import 'support/library_commands.dart';
import 'support/library_server.dart';
import 'story_test.dart' show RecordingModel;

const w = 'work-a';
const pro = 'deepseek-v4-pro';

class _Fixture extends RecordingModel {
  var summaries = 0;
  var selections = 0;
  bool invalidSelection = false;

  @override
  Future<KnowledgeSelection> selectKnowledge(
    Json directory,
    String instruction,
  ) async {
    selections++;
    if (invalidSelection) return KnowledgeSelection(['absent-key']);
    return super.selectKnowledge(directory, instruction);
  }

  bool fail = false;
  Completer<void>? pause;
  @override
  Future<String> summarize(String kind, List<String> inputs) async {
    final waiting = pause;
    if (waiting != null) await waiting.future;
    if (fail) throw StateError('失败');
    return '摘要 ${++summaries}';
  }
}

void main() {
  late Directory dir, root;
  late SqliteLibrary db;
  late Database sql;
  late LibraryService service;
  late _Fixture fixture;
  void open([NovelModel? model]) {
    db = SqliteLibrary.open(root, onOpen: (handle) => sql = handle);
    service = LibraryService(db, model: model ?? fixture);
  }

  void restart([NovelModel? model]) {
    db.close();
    open(model);
  }

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('novel-s3-');
    root = Directory('${dir.path}/data');
    fixture = _Fixture();
    open();
    await service.executeChange(createWork());
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });
  Future<Json> act(String id, String op, Json data) => service.executeChange(
    command(id, db.revision, op, data, target: CommandTarget.work(w)),
  );
  Future<void> chapter(int n) async {
    await act('c$n', 'createChapter', {'chapterId': 'c$n', 'title': '渡口'});
    await act('s$n', 'saveChapter', {'chapterId': 'c$n', 'body': '章节$n，木牌仍在。'});
  }

  Future<void> material() async {
    await service.executeChange(createLibrary(db.revision));
    final doc = saveDocument(db.revision);
    await service.executeChange(
      command('d', db.revision, 'saveDocument', {
        ...doc.payload,
        'version': {
          ...doc.payload['version'] as Json,
          'description': '渡口',
          'tags': ['登船'],
          'alwaysRead': false,
        },
      }, target: doc.target),
    );
    await act('links', 'setKnowledgeLinks', {
      'links': [
        {
          'libraryId': 'library-a',
          'versions': {'doc-a': 'v1'},
        },
      ],
    });
  }

  SettingsCatalog patch(Json roles) {
    final rev = db.modelSettings(service.model).revision;
    return db.changeSettings(
      SettingsChange.fromJson({
        'requestId': 'edit-$rev',
        'action': 'setWork',
        'expectedConfigRevision': rev,
        'work': w,
        'overrides': {'roles': roles},
      }),
      service.model,
    );
  }

  WorkflowRequest req(
    String id,
    String kind, {
    Json? extra,
    List<String> reviews = const [],
  }) => WorkflowRequest.fromJson({
    'id': id,
    'kind': kind,
    'work': w,
    'revision': db.revision,
    'options': <String, dynamic>{
      if (kind == 'write') ...{'instruction': '登船', 'reviews': reviews},
    },
    ...?extra,
  });
  Future<Json> run(WorkflowRequest request) async =>
      (await db.runWorkflow(request, service))['runs'].single;
  final conflict = throwsA(
    isA<LibraryFailure>().having((e) => e.code, 'code', contains('conflict')),
  );
  Future<void> interrupt(String at) async {
    const file = 'test/support/s3_interrupt.dart';
    final child = await Process.run(Platform.resolvedExecutable, [
      '--disable-dart-dev',
      '--packages=${(await Isolate.packageConfig)!.toFilePath()}',
      File(file).existsSync() ? file : 'agent/$file',
      root.path,
      at,
    ], includeParentEnvironment: false);
    expect(
      child.exitCode,
      -ProcessSignal.sigkill.signalNumber,
      reason: '${child.stdout} ${child.stderr}',
    );
  }

  for (final at in ['selection', 'proposal', 'memory']) {
    test('SIGKILL $at 后不自动恢复，显式继续沿用原参数与已提交成果', () async {
      if (at == 'selection') await material();
      if (at == 'memory') {
        await chapter(1);
        await chapter(2);
      }
      patch({
        'style': {'thinking': 'low'},
        'memory': {'temperature': 0.2},
      });
      db.close();
      try {
        await interrupt(at);
      } finally {
        open();
      }
      final report = db.workflows(w, task: 'interrupt')['runs'].single;
      final pending = report['binding']['attempts'] as List;
      expect(pending.last['status'], 'interrupted');
      expect(pending.first['status'], 'completed');
      if (at == 'memory') expect(db.covered(w), 1);
      if (at == 'proposal') expect(report['proposal'], isNotNull);
      patch({
        'style': {'thinking': 'high'},
        'memory': {'temperature': 0.5},
      });
      final replay = await run(WorkflowRequest.fromJson(report['request']));
      expect(replay['binding'], report['binding']);
      final done = await run(req('interrupt', 'resume'));
      expect(done['steps'].map((s) => s['status']), everyElement('completed'));
      final attempts = done['binding']['attempts'] as List;
      expect(done['binding']['preview'], report['binding']['preview']);
      expect(
        attempts.where(
          (a) =>
              a['role'] == pending.first['role'] &&
              a['target'] == pending.first['target'],
        ),
        hasLength(1),
      );
      if (at == 'memory') {
        expect(fixture.calls.map((c) => c.number), [2]);
        expect(db.covered(w), 2);
      } else {
        expect((await db.load()).work(w).proposals, hasLength(1));
      }
    });
  }

  test('格式 3 升级被强杀后旧数据和备份可读，重试成功且不重复迁移', () async {
    await chapter(1);
    final original = (await db.load()).toJson();
    // A synthetic old schema for fault injection. The tag-based exercise
    // independently creates a genuine v0.3.0 workspace.
    for (final table in [
      'model_attempts',
      'model_products',
      'model_bindings',
      'model_edits',
      'model_config',
      'model_versions',
      'model_overrides',
      'summary_picks',
      'summary_variants',
      'blurb_picks',
    ]) {
      sql.execute('DROP TABLE $table');
    }
    sql.userVersion = 3;
    db.close();
    try {
      // An external reader prevents a complete checkpoint. No upgrade or
      // published backup is safe until the reader releases its snapshot.
      final reader = sqlite3.open('${root.path}/${SqliteLibrary.fileName}');
      try {
        reader.execute('BEGIN');
        reader.select('SELECT * FROM state');
        final writer = sqlite3.open('${root.path}/${SqliteLibrary.fileName}');
        writer.execute('PRAGMA user_version=3');
        writer.dispose();
        expect(() => SqliteLibrary.open(root), throwsFormatException);
        expect(reader.userVersion, 3);
        expect(
          root.listSync().where((e) => e.path.contains('/backup-v3-')),
          isEmpty,
        );
      } finally {
        reader.dispose();
      }
      await interrupt('migration');
      final current = sqlite3.open('${root.path}/${SqliteLibrary.fileName}');
      try {
        expect(current.userVersion, 3);
        expect(
          current.select('SELECT title FROM works').single['title'],
          '作品 $w',
        );
        expect(
          current.select(
            "SELECT name FROM sqlite_master WHERE name='model_edits'",
          ),
          isEmpty,
        );
        expect(
          current.select('PRAGMA integrity_check').single.values.first,
          'ok',
        );
      } finally {
        current.dispose();
      }
      expect(
        root.listSync().where((e) => e.path.contains('/backup-v3-')),
        hasLength(1),
      );
    } finally {
      open();
    }
    expect(sql.userVersion, 4);
    expect((await db.load()).toJson(), original);
    restart();
    expect(
      root.listSync().where((e) => e.path.contains('/backup-v3-')),
      hasLength(2),
    );
    expect((await db.load()).toJson(), original);
  });

  test('无模型 HTTP 设置保存与启用分开，过期并发写拒绝，重启重放不改业务修订', () async {
    db.close();
    var server = await LibraryAgentProcess.start(dir);
    final save = {
      'action': 'save',
      'expectedConfigRevision': 0,
      'requestId': 'save',
      'name': '甲',
      'profile': 'p',
      'parent': compatibilityVersion,
      'overrides': {
        'roles': {
          'plan': {'thinking': 'low'},
        },
      },
    };
    try {
      expect(
        (await server.request(modelSettingsPath, authenticated: false)).$1,
        401,
      );
      final created = await server.request(modelSettingsPath, body: save);
      expect(created.$1, 200, reason: created.$2.toString());
      final id = created.$2['selected']['id'];
      expect(created.$2['activeVersion'], compatibilityVersion);
      expect(
        (await server.request(
          modelSettingsPath,
          body: {...save, 'requestId': 'new'},
        )).$1,
        409,
      );
      final enabled = await server.request(
        modelSettingsPath,
        body: {
          'requestId': 'enable',
          'action': 'activate',
          'version': id,
          'expectedConfigRevision': 1,
        },
      );
      expect(enabled.$2['activeVersion'], id);
      await server.stop(abrupt: true);
      server = await LibraryAgentProcess.start(dir);
      final repeated = await server.request(modelSettingsPath, body: save);
      expect(repeated.$2['configRevision'], 2);
      expect(repeated.$2['revision'], 1);
      expect(repeated.$2['mode'], 'offline');
      expect(repeated.$2['versions'], hasLength(2));
      final preview = await server.request(
        modelPreviewPath,
        body: {'work': w, 'kind': 'plan'},
      );
      expect(preview.$2['roles'].single['parameters']['thinking'], 'low');
      expect(
        (await server.request(
          modelSettingsPath,
          body: {...save, 'name': '乙'},
        )).$1,
        409,
      );
    } finally {
      await server.stop();
      open();
    }
  });

  for (final first in ['style', 'continuity']) {
    test('模拟 HTTP 双审 $first 先返回，任务间切换作品和方案，显式重试只发原文笔参数', () async {
      await material();
      await service.executeChange(createWork(db.revision, 'B'));
      final gate = Completer<void>(), started = Completer<void>();
      final wires = <Json>[];
      final client = MockClient((r) async {
        final j = jsonDecode(r.body) as Json;
        wires.add(j);
        final max = j['max_tokens'];
        if (max == 503 || max == 504) {
          if (!started.isCompleted && wires.length == 4) started.complete();
          if ((max == 503 ? 'continuity' : 'style') != first) await gate.future;
        }
        final output = switch (max) {
          501 => {'keys': []},
          502 => {'title': '渡口', 'body': '林舟登船。'},
          _ => {'rows': []},
        };
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'model': j['model'],
              'choices': [
                {
                  'index': 0,
                  'message': {
                    'role': 'assistant',
                    'content': jsonEncode(output),
                    'reasoning_content': 'DO_NOT_STORE',
                  },
                  'finish_reason': 'stop',
                },
              ],
              'usage': {
                'prompt_tokens': 20,
                'completion_tokens': 10,
                'total_tokens': 30,
              },
            }),
          ),
          max == 504 && wires.where((v) => v['max_tokens'] == 504).length == 1
              ? 429
              : 200,
        );
      });
      addTearDown(client.close);
      final model = DeepSeekNovelModel(client: client, apiKey: 'test-only-key');
      service = LibraryService(db, model: model);
      patch({
        'selection': {'maxOutputTokens': 501},
        'write': {'maxOutputTokens': 502, 'temperature': 0.9},
        'continuity': {'maxOutputTokens': 503, 'thinking': 'high'},
        'style': {
          'maxOutputTokens': 504,
          'thinking': 'low',
          'provider': 'deepseek',
          'model': pro,
        },
      });
      final q = req('dual', 'write', reviews: ['continuity', 'style']);
      final pending = run(q);
      await started.future.timeout(const Duration(seconds: 3));
      // Keep one reviewer blocked until the other one's status is durable.
      for (var i = 0; i < 100; i++) {
        final a = sql.select('SELECT status FROM model_attempts WHERE role=?', [
          first,
        ]).single;
        if (a['status'] != 'running') break;
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(
        sql
            .select("SELECT role FROM model_attempts WHERE status='running'")
            .single['role'],
        first == 'style' ? 'continuity' : 'style',
      );
      final duplicate = await run(q);
      expect(duplicate['steps'].first['status'], 'completed');
      patch({
        'style': {'thinking': 'max'},
      });
      await service.executeChange(createWork(db.revision, 'C'));
      gate.complete();
      final failed = await pending;
      expect(failed['steps'].last['status'], 'failed');
      restart();
      service = LibraryService(db);
      expect((await run(q))['proposal'], failed['proposal']);
      await expectLater(
        run(req('dual', 'resume')),
        throwsA(isA<LibraryFailure>()),
      );
      expect(wires, hasLength(4));
      service = LibraryService(db, model: fixture);
      await expectLater(
        run(req('dual', 'resume')),
        throwsA(
          isA<LibraryFailure>().having(
            (e) => e.code,
            'code',
            'model_unavailable',
          ),
        ),
      );
      service = LibraryService(db, model: model);
      final done = await run(req('dual', 'resume'));
      expect(done['steps'].map((s) => s['attempts']), [1, 1, 2]);
      expect(done['steps'].last['status'], 'completed');
      expect(wires, hasLength(5));
      expect(wires.last['reasoning_effort'], 'low');
      expect(wires.last['model'], pro);
      final details = db.bindingDetails(
        done['binding']['id'],
        work: w,
        inputs: true,
      );
      expect(details['attempts'], hasLength(5));
      expect(
        (details['attempts'] as List).singleWhere(
          (a) => a['status'] == 'failed',
        )['reason'],
        'http_429',
      );
      expect(details['attempts'].last['messages'], wires.last['messages']);
      expect(details['attempts'].last['attempt'], 2);
      expect(details['preview']['configRevision'], 1);
      expect(details['work'], w);
      expect(jsonEncode(details), isNot(contains('DO_NOT_STORE')));
      expect(jsonEncode(details), isNot(contains('test-only-key')));
      expect(
        () => db.bindingDetails(done['binding']['id'], work: 'B'),
        throwsA(isA<LibraryFailure>()),
      );
      expect(db.workflows(w)['runs'].single.containsKey('binding'), isFalse);
      expect((await db.load()).work(w).proposals, hasLength(1));
    });
  }
  test('不缓存无效选材，成功后快照写入失败仍复用已核验选材', () async {
    await material();
    fixture.invalidSelection = true;
    final first = await run(req('select', 'write'));
    expect(first['binding']['attempts'].single['reason'], 'invalid_selection');
    fixture.invalidSelection = false;
    sql.execute(
      "CREATE TEMP TRIGGER abort_input BEFORE INSERT ON task_inputs BEGIN SELECT RAISE(ABORT, 'fail'); END",
    );
    final second = await run(req('select', 'resume'));
    expect(second['steps'].first['status'], 'failed');
    expect(second['binding']['attempts'].last['status'], 'completed');
    expect(fixture.selections, 2);
    restart();
    final last = await run(req('select', 'resume'));
    expect(last['steps'].first['status'], 'completed');
    expect(fixture.selections, 2);
    expect(last['binding']['attempts'].length, 3);
  });

  test('旧任务缺提供者时拒绝恢复，已知原提供者时按旧规则继续', () async {
    final q = req('legacy', 'write', reviews: ['style']);
    final done = await run(q);
    final id = done['binding']['id'];
    // Simulate a v3 task interrupted before its review, without v4 evidence.
    sql.execute("DELETE FROM model_products WHERE binding=?", [id]);
    sql.execute("DELETE FROM model_attempts WHERE binding=?", [id]);
    sql.execute("DELETE FROM model_bindings WHERE id=?", [id]);
    sql.execute("UPDATE creative_runs SET provider=NULL WHERE id='legacy'");
    sql.execute(
      "UPDATE creative_steps SET status='interrupted',output=NULL,usage=NULL WHERE role='style'",
    );
    patch({
      'style': {'thinking': 'high'},
    });
    restart();
    expect((await run(q))['binding'], isNull);
    await expectLater(
      run(req('legacy', 'resume')),
      throwsA(
        isA<LibraryFailure>().having(
          (e) => e.code,
          'code',
          'model_unavailable',
        ),
      ),
    );
    expect((await run(q))['binding'], isNull);
    sql.execute(
      "UPDATE creative_runs SET provider='fixture/local' WHERE id='legacy'",
    );
    final resumed = await run(req('legacy', 'resume'));
    expect(resumed['steps'].last['status'], 'completed');
    expect(resumed['binding']['attempts'].single['role'], 'style');
    expect(
      resumed['binding']['preview']['roles'].last['parameters']['thinking'],
      'off',
    );
    expect((await db.load()).work(w).proposals, hasLength(1));
  });

  test('换方案重审链接原任务，原任务保持不变', () async {
    final first = await run(req('first', 'write'));
    expect(first['binding']['skips'].single['role'], 'selection');
    patch({
      'style': {'thinking': 'low'},
    });
    final next = await run(
      req(
        'next',
        'review',
        extra: {
          'previousTask': 'first',
          'options': {
            'proposalId': first['proposal'],
            'reviews': ['style'],
          },
        },
      ),
    );
    expect(next['binding']['previous'], first['binding']['id']);
    expect(next['steps'].single['status'], 'completed');
    expect(
      next['binding']['preview']['roles'].single['parameters']['thinking'],
      'low',
    );
    expect(
      db.workflows(w, task: 'first')['runs'].single['binding'],
      first['binding'],
    );
    expect((await db.load()).work(w).proposals, hasLength(1));
  });

  test('备份路径和缺少活动目录的已升级工作区拒绝初始化空库', () {
    final backup = dir.createTempSync('backup-v3-');
    File('${backup.path}/library.sqlite').createSync();
    expect(() => SqliteLibrary.open(backup), throwsFormatException);
    expect(() => SqliteLibrary.open(dir), throwsFormatException);
    expect(Directory('${dir.path}/store-v3').existsSync(), isFalse);
  });

  test('预览在启动前校验，重放先查回执，临时参数冲突，配置变更不阻止接受', () async {
    await chapter(1);
    await act('memory', 'rebuildMemory', {});
    final original = (await db.load()).toJson();
    final story = db.story(w, 1);
    final r = SettingsPreviewRequest.fromJson({
      'kind': 'edit',
      'reviews': [],
      'work': w,
      'temporary': {
        'roles': {
          'edit': {'temperature': 0.6},
        },
      },
    });
    final config = db.previewSettings(r, fixture).bind(r);
    final edit = command('edit', db.revision, 'proposeEdit', {
      'chapterId': 'c1',
      'start': 2,
      'end': 3,
      'instruction': '换个字',
    }, target: CommandTarget.work(w)).toV3();
    final c = LibraryCommand.fromV3({...edit, 'modelSettings': config.data});
    expect(LibraryCommand.fromV3(c.toJson()).fingerprint, c.fingerprint);
    expect(c.fingerprint, isNot(LibraryCommand.fromV3(edit).fingerprint));
    patch({
      'memory': {'thinking': 'high'},
    });
    expect(db.story(w, 1), story);
    expect((await db.load()).toJson(), original);
    await expectLater(service.executeChange(c), conflict);
    expect(db.actionBinding('edit'), isNull);
    final fresh = LibraryCommand.fromV3({
      ...edit,
      'modelSettings': db.previewSettings(r, fixture).bind(r).data,
    });
    await service.executeChange(fresh);
    final proposal = (await db.load()).work(w).proposals.single.proposal;
    expect(proposal.body, startsWith('章节'));
    expect(proposal.body, endsWith('，木牌仍在。'));
    final binding = db.actionBinding('edit')!;
    final frozen = db.bindingDetails(binding, work: w);
    expect(db.productOrigin(w, 'proposal', proposal.id)!['binding'], binding);
    patch({
      'edit': {'temperature': 0.3},
    });
    restart();
    expect(db.bindingDetails(binding, work: w), frozen);
    expect((await service.executeChange(fresh))['reused'], true);
    await expectLater(service.executeChange(c), conflict);
    await act('accept', 'acceptProposal', {'proposalId': proposal.id});
    expect(db.covered(w), 0);
    await act('new-memory', 'rebuildMemory', {});
    expect(db.covered(w), 1);
    expect(db.actionBinding('new-memory'), isNot(binding));
    expect(db.bindingDetails(binding, work: w), frozen);
  });

  test('重算改变任务实际读取的摘要后，旧提案不可接受，历史仍能回看', () async {
    await chapter(1);
    await act('build', 'rebuildMemory', {});
    final tree = SummaryScope.parse(db.summaries(w));
    for (final s in tree.values) {
      await db.derive({
        'kind': 'summary',
        'source': s.source,
        'work': w,
        'until': null,
      }, fixture);
    }
    final draft = await run(req('draft', 'write'));
    final before = db.taskDetails(
      w,
      draft['steps'].first['writing']['snapshot']['request'],
    );
    await db.derive({
      'kind': 'summary',
      'source': tree.keys.last,
      'work': w,
      'until': null,
      'recompute': true,
      'requestId': 'change-book',
    }, fixture);
    await expectLater(
      act('accept', 'acceptProposal', {'proposalId': draft['proposal']}),
      throwsA(isA<LibraryFailure>()),
    );
    expect(db.taskDetails(w, before['snapshot']['request']), before);
    expect((await db.load()).work(w).chapters, hasLength(1));
  });

  test('同一摘要不同参数并发重算各自调用，迟到请求不能覆盖先完成的选择', () async {
    await chapter(1);
    final source = SummaryScope.parse(db.summaries(w)).keys.first;
    final base = {
      'work': w,
      'source': source,
      'until': null,
      'kind': 'summary',
    };
    await db.derive(base, fixture);
    final waiting = fixture.pause = Completer<void>();
    final slow = db.derive({
      ...base,
      'requestId': 'slow',
      'recompute': true,
    }, fixture);
    fixture.pause = null;
    patch({
      'summary': {'temperature': 0.6},
    });
    final fast = await db
        .derive({...base, 'requestId': 'fast', 'recompute': true}, fixture)
        .timeout(const Duration(seconds: 2));
    waiting.complete();
    await expectLater(slow, conflict);
    expect(fixture.summaries, 3);
    expect((await db.derive(base, null))['origin'], fast['origin']);
  });

  test('重算失败保留旧摘要；成功只失效祖先，重放和缓存指向原产物，已保存简介不变', () async {
    await chapter(1);
    await chapter(2);
    Json summary(String source) => {
      'kind': 'summary',
      'work': w,
      'source': source,
      'until': null,
    };
    final initial = SummaryScope.parse(db.summaries(w));
    for (final s in initial.values) {
      await db.derive(summary(s.source), fixture);
    }
    final root = initial.values.last.source;
    await act('blurb', 'saveBlurb', {'source': root, 'text': '作者简介'});
    final leaf = initial.keys.first;
    final cached = await db.derive(summary(leaf), fixture);
    patch({
      'summary': {'temperature': 0.7},
    });
    final again = await db.derive({
      ...summary(leaf),
      'requestId': 'read-original',
    }, fixture);
    expect(again['origin'], cached['origin']);
    expect(db.bindingDetails(again['bindingId'], work: w)['attempts'], isEmpty);
    final redo = {...summary(leaf), 'recompute': true, 'requestId': 'redo'};
    fixture.fail = true;
    await expectLater(db.derive(redo, fixture), throwsA(isA<LibraryFailure>()));
    expect((await db.derive(summary(leaf), fixture))['text'], cached['text']);
    expect(db.summaries(w)['blurb']['current'], true);
    fixture.fail = false;
    final both = await Future.wait([
      db.derive(redo, fixture),
      db.derive(redo, fixture),
    ]);
    expect(both.first, both.last);
    expect(both.first['origin'], isNot(cached['origin']));
    final before = fixture.summaries;
    restart();
    expect((await db.derive(redo, null))['replayed'], true);
    expect((await db.derive(summary(leaf), null))['text'], both.first['text']);
    expect(fixture.summaries, before);
    final page = db.summaries(w);
    expect(page['blurb'], {'text': '作者简介', 'current': false});
    expect(SummaryScope.parse(page).values.map((s) => s.status), [
      'ready',
      'ready',
      'stale',
      'stale',
    ]);
    await expectLater(db.derive({...redo, 'source': root}, fixture), conflict);
  });

  test('单轮讨论、未关联资料和深度建议分别绑定，重复回看零调用', () async {
    await chapter(1);
    await act('talk', 'createDiscussion', {
      'id': 'd',
      'chapterId': 'c1',
      'title': '线索',
    });
    final q = SettingsPreviewRequest.fromJson({
      'kind': 'discussion',
      'work': w,
      'temporary': {
        'roles': {
          'discussion': {'thinking': 'high'},
        },
      },
    });
    final config = db.previewSettings(q, fixture).bind(q);
    for (final id in ['a', 'b']) {
      final c = LibraryCommand.fromV3({
        ...command(
          id,
          db.revision,
          'sendDiscussionMessage',
          {'messageId': 'msg-$id', 'body': '讨论登船'},
          target: CommandTarget.discussion(workId: w, discussionId: 'd'),
        ).toV3(),
        if (id == 'a') 'modelSettings': config.data,
      });
      await service.executeChange(c);
      final details = db.bindingDetails(db.actionBinding(id)!, work: w);
      expect(
        details['preview']['roles'].last['parameters']['thinking'],
        id == 'a' ? 'high' : 'off',
      );
      expect(details['products'].single['kind'], 'discussion');
      expect((await service.executeChange(c))['reused'], true);
    }
    await service.executeChange(createLibrary(db.revision));
    await service.executeChange(saveDocument(db.revision, workId: null));
    patch({
      'document': {'temperature': 0.7},
    });
    final result = await db.derive({
      'kind': 'document',
      'library': 'library-a',
      'document': 'doc-a',
      'version': 'v1',
      'requestId': 'doc',
    }, fixture);
    final details = db.bindingDetails(result['bindingId']);
    expect(
      details['preview']['roles'].single['parameters'].containsKey(
        'temperature',
      ),
      isFalse,
    );
    final advice = await db.impactAdvice(
      w,
      db.revision,
      1,
      null,
      fixture,
      requestId: 'advice',
    );
    expect(
      db
          .bindingDetails(advice['bindingId'], work: w)['attempts']
          .single['role'],
      'impactAdvice',
    );
    expect(
      (await db.impactAdvice(
        w,
        db.revision,
        1,
        null,
        null,
        requestId: 'advice',
      ))['replayed'],
      true,
    );
  });
}
