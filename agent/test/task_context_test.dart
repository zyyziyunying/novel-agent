import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:genkit/genkit.dart';
import 'package:genkit_openai/genkit_openai.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import 'story_test.dart' show event, plan, RecordingModel;
import 'support/library_commands.dart';
import 'support/library_server.dart';

class _Model extends RecordingModel {
  final directories = <Json>[], inputs = <Json>[];
  List<String>? keys;
  bool fail = false;
  Completer<void>? wait;
  @override
  Future<KnowledgeSelection> selectKnowledge(
    Json directory,
    String instruction,
  ) async {
    directories.add(directory);
    final needle = jsonEncode(directory['acceptedChapters']).contains('盲医')
        ? '盲医'
        : '船夫';
    return KnowledgeSelection(
      keys ??
          [
            for (final d in directory['knowledgeCatalog'])
              if (d['title'] == needle) d['key'],
          ],
      usage: {'inputTokens': 7},
    );
  }

  @override
  Future<ModelDraft> write(
    Json context,
    String instruction, {
    bool edit = false,
  }) async {
    inputs.add(context);
    if (wait != null) await wait!.future;
    return const ModelDraft('后续', '替换', usage: {'totalTokens': 17});
  }

  @override
  Future<String> discuss(Json context, String instruction) async {
    inputs.add(context);
    if (fail) throw StateError('fail');
    return '讨论结果';
  }
}

void main() {
  const w = 'work-a';
  late Directory root;
  late Database sql;
  late SqliteLibrary db;
  late LibraryService service;
  late _Model model;
  int sequence = 0;
  void open() {
    db = SqliteLibrary.open(
      Directory('${root.path}/data'),
      onOpen: (v) => sql = v,
    );
    service = LibraryService(db, model: model);
  }

  setUp(() async {
    root = Directory.systemTemp.createTempSync('s5-');
    model = _Model();
    open();
    await service.executeChange(createWork());
  });
  tearDown(() {
    db.close();
    root.deleteSync(recursive: true);
  });
  LibraryCommand req(String op, Json payload) => command(
    'task-${++sequence}',
    db.revision,
    op,
    payload,
    target: CommandTarget.work(w),
  );
  Future<void> act(String op, [Json payload = const {}]) async {
    await service.executeChange(req(op, payload));
  }

  Future<void> add(int n, String body) async {
    await act('createChapter', {'chapterId': 'c$n', 'title': '来客'});
    await act('saveChapter', {'chapterId': 'c$n', 'body': body});
  }

  Future<void> choose(Json p) async {
    await act('savePlan', p);
    await act('choosePlan', {'version': p['version']});
  }

  Future<void> materials({String requiredBody = '必读全文'}) async {
    await service.executeChange(createLibrary(db.revision));
    final versions = <String, String>{};
    for (final title in ['盲医', '船夫', '必读', '旧资料']) {
      final spec = saveDocument(
        db.revision,
        documentId: title,
        body: title == '必读' ? requiredBody : '$title-全文',
      );
      versions[title] = 'v1';
      await service.executeChange(
        command('save-$title', db.revision, 'saveDocument', {
          ...spec.payload,
          'version': {
            ...spec.payload['version'] as Json,
            'title': title,
            if (title != '旧资料') 'description': '小传-$title',
            if (title == '必读') 'alwaysRead': true,
          },
        }, target: spec.target),
      );
    }
    await act('setKnowledgeLinks', {
      'links': [
        {'libraryId': 'library-a', 'versions': versions},
      ],
    });
  }

  Matcher failure(String code) =>
      throwsA(isA<LibraryFailure>().having((e) => e.code, 'code', code));
  LibraryCommand write() => req('proposeChapter', {'instruction': '续写下一章'});
  for (final who in ['盲医', '船夫']) {
    test('同名来客依据章尾选择$who，目录、快照与实际请求逐项一致', () async {
      await materials();
      await add(1, '有人推门，是$who。');
      await act('rebuildMemory');
      final c = write();
      await service.executeChange(c);
      final dir = model.directories.single, input = model.inputs.single;
      expect(jsonEncode(dir), contains('有人推门，是$who。'));
      expect(jsonEncode(dir), isNot(contains('-全文')));
      expect(input['readDocuments'].map((v) => v['documentId']).toSet(), {
        who,
        '必读',
        '旧资料',
      });
      expect(
        jsonEncode(input),
        isNot(contains(who == '盲医' ? '船夫-全文' : '盲医-全文')),
      );
      final details = db.taskDetails(w, c.requestId);
      final snap = TaskSnapshot.fromJson(details['snapshot']);
      expect(snap.project('selector'), dir);
      expect(snap.project('writer'), input);
      expect(snap.project('reviewer'), input);
      expect(() => snap.project('discussion'), throwsFormatException);
      expect(
        () => snap.project('writer')['workId'] = 'b',
        throwsUnsupportedError,
      );
      expect(details['attempts'].single['usage']['totalTokens'], 17);
      expect(snap.data['selection']['usage']['inputTokens'], 7);
      expect(
        snap.data['generation']['units'],
        taskUnits('proposeChapter', input, '续写下一章'),
      );
      db.close();
      open();
      expect(db.taskDetails(w, c.requestId), details);
      expect(
        () => db.taskDetails('work-b', c.requestId),
        throwsA(isA<LibraryFailure>()),
      );
    });
  }
  test('第12章查询、第13章角色写作、第14章规划只在允许的场景看到姓名', () async {
    await materials();
    for (var n = 1; n <= 12; n++) {
      await add(n, n == 12 ? '署名模糊' : '雨声$n');
    }
    model.run = (c) => c.number == 12
        ? [event('署名模糊'), event('署名模糊', observer: '阿岚', value: '私下获知')]
        : [];
    await act('rebuildMemory');
    await choose({
      ...plan('future', first: 14, last: 14, outcomes: ['揭名陈默']),
      'conceal': ['陈默'],
    });
    final point = db.inspectPoint(w, 12, viewer: '林舟');
    expect(jsonEncode(point), isNot(contains('陈默')));
    expect(jsonEncode(point), isNot(contains('私下获知')));
    expect(model.inputs, isEmpty);
    await act('proposeChapter', {'instruction': '续写', 'viewpoint': '林舟'});
    for (final input in [model.directories.single, model.inputs.single]) {
      expect(jsonEncode(input), isNot(contains('陈默')));
      expect(jsonEncode(input), isNot(contains('私下获知')));
      expect(jsonEncode(input), contains('署名模糊'));
    }
    final h = db.inspectPoint(w, 12, forecast: 14)['hypotheses'].single;
    expect(h['status'], 'planned');
    expect(h['plan']['outcomes'], ['揭名陈默']);
    await expectLater(
      act('proposeChapter', {'instruction': '提前出现陈默'}),
      failure('visibility_conflict'),
    );
    expect(model.directories, hasLength(1));
  });
  test('必读正文含禁用信息，报告冲突且没有写作调用', () async {
    await materials(requiredBody: '寄信人是陈默');
    await expectLater(
      act('proposeChapter', {'instruction': '开篇', 'withhold': '陈默'}),
      failure('visibility_conflict'),
    );
    expect(jsonEncode(model.directories), isNot(contains('陈默')));
    expect(model.inputs, isEmpty);
  });
  test('补读只接受有效证据键，非法、重复、过量以及超预算均不发送生成请求', () async {
    for (var i = 1; i <= 4; i++) {
      await add(i, '原文$i');
    }
    model.run = (c) => [event(c.body, subject: c.chapterId, value: '标记')];
    await act('rebuildMemory');
    for (final keys in [
      ['work-b/c1'],
      ['evidence:9'],
      ['evidence:0', 'evidence:0'],
      ['evidence:0', 'evidence:1', 'evidence:2'],
    ]) {
      model.keys = keys;
      await expectLater(
        service.executeChange(write()),
        failure(keys.length > 2 ? 'input_budget' : 'invalid_selection'),
      );
    }
    await expectLater(
      act('proposeChapter', {'instruction': '甲' * 32000}),
      failure('input_budget'),
    );
    expect(model.inputs, isEmpty);
    model.keys = ['evidence:0'];
    final c = write();
    await service.executeChange(c);
    final item = model.inputs.single['evidence'].single;
    expect(item['body'], '原文3');
    expect(item['chapterId'], 'c3');
    expect(jsonEncode(model.directories.last), isNot(contains('原文3')));
    expect(db.taskDetails(w, c.requestId)['snapshot']['reads'].last['end'], 3);
  });
  test('百章续写和局部改稿不读取无关正文或可选资料原文，保留选区外内容', () async {
    await materials();
    model.run = (c) => [];
    for (var n = 1; n <= 100; n++) {
      await add(n, n == 100 ? '${"末" * 1000}船夫' : '历史$n。');
    }
    await act('rebuildMemory');
    // Broken unused objects make a full workspace read observably fail.
    sql.execute("UPDATE objects SET content='不可读' WHERE content='历史80。'");
    sql.execute("UPDATE knowledge SET data='bad' WHERE document='盲医'");
    await service.executeChange(write());
    final sent = model.inputs.single;
    expect((sent['acceptedChapters'] as List).single['body'].length, 800);
    expect(jsonEncode(sent), isNot(contains('历史80')));
    expect(jsonEncode(sent), isNot(contains('chapterHeads')));
    final c = req('proposeEdit', {
      'chapterId': 'c2',
      'start': 0,
      'end': 2,
      'instruction': '调整语气',
    });
    await service.executeChange(c);
    expect(model.inputs.last['acceptedChapters'].single['body'], '历史2。');
    expect(model.inputs.last['until'], 1);
    final id = 'proposal-${c.expectedRevision + 1}';
    expect(db.proposal(w, id).proposal.body, '替换2。');
    await act('acceptProposal', {'proposalId': id});
    expect(db.body(w, 'c2', 'version-${db.revision}'), '替换2。');
  });
  test('讨论中断后复用同一份选材与摘要，新增有效摘要不改写历史输入', () async {
    await materials();
    await add(1, '船夫来信。');
    await act('createDiscussion', {
      'id': 'd',
      'chapterId': 'c1',
      'title': '讨论',
    });
    final c = command('talk', db.revision, 'sendDiscussionMessage', {
      'messageId': 'm',
      'body': '如何转折',
    }, target: CommandTarget.discussion(workId: w, discussionId: 'd'));
    model.fail = true;
    await service.executeChange(c);
    final snapshot = db.taskDetails(w, 'talk')['snapshot'];
    db.close();
    open();
    for (final scope in SummaryScope.parse(db.summaries(w)).values) {
      await db.derive({
        'work': w,
        'source': scope.source,
        'until': null,
        'kind': 'summary',
      }, model);
    }
    model.fail = false;
    await service.executeChange(c);
    expect(model.directories, hasLength(1));
    expect(model.inputs, hasLength(2));
    expect(model.inputs.last, model.inputs.first);
    expect(db.taskDetails(w, 'talk')['snapshot'], snapshot);
    expect(db.taskDetails(w, 'talk')['attempts'], hasLength(2));
    expect(
      (await db.load()).work(w).discussions.single.turns.single.status,
      'completed',
    );
    await act('rebuildMemory');
    await service.executeChange(write());
    expect(model.inputs.last['summaries'], isNotEmpty);
  });
  test('生成中改用计划拦截旧结果，备选不影响已生成提案', () async {
    await choose(plan('one'));
    model.wait = Completer<void>();
    final old = service.executeChange(write());
    while (model.inputs.isEmpty) {
      await Future<void>.delayed(Duration.zero);
    }
    await choose(plan('two'));
    model.wait!.complete();
    await expectLater(old, failure('version_conflict'));
    expect((await db.load()).works.single.proposals, isEmpty);
    await service.executeChange(write());
    final id = 'proposal-${db.revision}';
    await act('savePlan', plan('three'));
    await act('acceptProposal', {'proposalId': id});
    expect((await db.load()).work(w).chapters.single.body, '替换');
  });
  test('服务重启后可经鉴权接口回看快照，拒绝跨作品请求', () async {
    final c = write();
    await service.executeChange(c);
    db.close();
    final server = await LibraryAgentProcess.start(root, fixture: true);
    try {
      final page = await server.request(
        '/v3/task?work=$w&request=${c.requestId}',
      );
      expect(page.$1, 200);
      expect(
        TaskSnapshot.fromJson(page.$2['snapshot']).project('writer'),
        model.inputs.single,
      );
      expect(
        (await server.request('/v3/task?work=other&request=${c.requestId}')).$1,
        400,
      );
    } finally {
      await server.stop();
      open();
    }
  });

  test('模拟 DeepSeek HTTP 逐步比对选材、写作、讨论输入与用量', () async {
    await materials();
    await add(1, '盲医推门。');
    await act('rebuildMemory');
    final prompts = <String>[];
    final client = MockClient((r) async {
      final body = jsonDecode(r.body) as Json;
      final messages = body['messages'] as List;
      final raw = messages.firstWhere((m) => m['role'] == 'user')['content'];
      final text = raw is String
          ? raw
          : (raw as List).map((v) => v['text']).join();
      prompts.add(text);
      final selecting = prompts.length.isOdd;
      return http.Response(
        jsonEncode({
          'id': 'task',
          'object': 'chat.completion',
          'created': 1,
          'model': 'deepseek-flash',
          'choices': [
            {
              'index': 0,
              'message': {
                'role': 'assistant',
                'content': jsonEncode(
                  selecting
                      ? {
                          'keys': [
                            jsonEncode(['library-a', '盲医', 'v1']),
                          ],
                        }
                      : {'title': '续章', 'body': '来信。'},
                ),
              },
              'finish_reason': 'stop',
            },
          ],
          'usage': {
            'prompt_tokens': 30,
            'completion_tokens': 10,
            'total_tokens': 40,
          },
        }),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    addTearDown(client.close);
    final ai = Genkit(
      isDevEnv: false,
      plugins: [deepSeek(apiKey: 'test-key', httpClient: client)],
    );
    final live = LibraryService(db, model: DeepSeekNovelModel(ai));
    await act('createDiscussion', {
      'id': 'd',
      'chapterId': 'c1',
      'title': '来客',
    });
    for (final op in ['proposeChapter', 'sendDiscussionMessage']) {
      final c = op == 'proposeChapter'
          ? write()
          : command('talk-http', db.revision, op, {
              'messageId': 'm1',
              'body': '讨论线索',
            }, target: CommandTarget.discussion(workId: w, discussionId: 'd'));
      await live.executeChange(c);
      final page = db.taskDetails(w, c.requestId);
      final snap = TaskSnapshot.fromJson(page['snapshot']);
      final instruction = snap.data['instruction'] as String;
      expect(
        prompts[prompts.length - 2],
        selectionPrompt(snap.project('selector'), instruction),
      );
      expect(
        prompts.last,
        taskPrompt(
          op,
          snap.project(op == 'proposeChapter' ? 'writer' : 'discussion'),
          instruction,
        ),
      );
      expect(prompts.last, isNot(contains('船夫-全文')));
      expect(prompts.last, contains('盲医-全文'));
      expect(page['attempts'].single['usage'], isNotEmpty);
      expect(snap.data['selection']['usage'], isNotEmpty);
    }
    expect(prompts, hasLength(4));
  });
  test('讨论转改稿沿用实际上下文，选定目标变化后不能接受旧提案', () async {
    await add(1, '船夫来信。');
    await add(2, '后章不应出现。');
    await act('createDiscussion', {
      'id': 'd',
      'chapterId': 'c1',
      'title': '来客',
    });
    await choose(plan('v1'));
    final talk = command('d1', db.revision, 'sendDiscussionMessage', {
      'messageId': 'm',
      'body': '讨论',
    }, target: CommandTarget.discussion(workId: w, discussionId: 'd'));
    await service.executeChange(talk);
    final loaded = await db.load();
    final source = DiscussionSource(
      workId: w,
      discussionId: 'd',
      messageId: loaded.work(w).discussions.single.messages.last.id,
    );
    final proposal = discussionEditProposal(
      workspace: loaded,
      source: source,
      id: 'p',
      chapterId: 'c1',
      start: 0,
      end: 2,
      replacement: '盲医',
    );
    await act('adoptDiscussionMessage', {
      'source': source.toJson(),
      'proposal': proposal.toJson(),
    });
    final saved = db.proposal(w, 'p').proposal;
    expect(saved.context['taskRequest'], 'd1');
    expect(jsonEncode(saved.context), isNot(contains('后章不应出现')));
    expect(saved.body, '盲医来信。');
    await choose(plan('v2'));
    await expectLater(
      act('acceptProposal', {'proposalId': 'p'}),
      failure('version_conflict'),
    );
  });

  test('即使模型自行猜中禁用词也不生成可接受提案', () async {
    await expectLater(
      act('proposeChapter', {'instruction': '写新章', 'withhold': '替换'}),
      failure('visibility_conflict'),
    );
    expect(model.inputs, hasLength(1));
    expect((await db.load()).work(w).proposals, isEmpty);
  });
  test('一轮消息较长时优先保留必读全文，按预算去掉较早轮次并记录原因', () async {
    await materials(requiredBody: '必' * 22000);
    await act('createDiscussion', {
      'id': 'd',
      'chapterId': null,
      'title': '讨论',
    });
    Future<void> send(String id, String text) async {
      await service.executeChange(
        command(id, db.revision, 'sendDiscussionMessage', {
          'messageId': id,
          'body': text,
        }, target: CommandTarget.discussion(workId: w, discussionId: 'd')),
      );
    }

    for (var i = 0; i < 4; i++) {
      await send('long-$i', '问' * 2500);
    }
    final snap = TaskSnapshot.fromJson(db.taskDetails(w, 'long-3')['snapshot']);
    expect(snap.data['warnings'].join(), contains('省略'));
    expect(snap.project('selector')['discussionMessages'], hasLength(7));
    expect(
      snap.project('discussion')['discussionMessages'].length,
      lessThan(7),
    );
    expect(jsonEncode(snap.project('discussion')), contains('必' * 22000));
    expect(snap.data['generation']['units'], lessThanOrEqualTo(32000));
  });

  test('规划推演只根据截止章有效证据核对前置结果，禁止角色查询混入未来计划', () async {
    await choose(plan('first', outcomes: ['拆信', '揭名']));
    await choose({
      ...plan('later', point: 'next', first: 3, last: 3),
      'dependencies': ['first'],
    });
    await add(1, '拆信');
    await act('rebuildMemory');
    final premise = db
        .inspectPoint(w, 1, forecast: 3)['hypotheses']
        .single['premises']
        .single;
    expect(premise['confirmed'], ['拆信']);
    expect(premise['unverified'], ['揭名']);
    expect(
      () => db.inspectPoint(w, 1, viewer: '林舟', forecast: 3),
      throwsFormatException,
    );
  });
  test('生成资料简介仅附带作者要求和指定版本内容', () async {
    await materials();
    final out = await db.derive({
      'kind': 'document',
      'library': 'library-a',
      'document': '船夫',
      'version': 'v1',
      'instruction': '只写身份',
    }, model);
    expect(out['text'], contains('只写身份'));
    expect(out['text'], contains('船夫-全文'));
    expect(out['text'], isNot(contains('盲医')));
  });
}
