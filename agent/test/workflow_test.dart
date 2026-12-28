import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:genkit/genkit.dart';
import 'package:genkit_openai/genkit_openai.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import 'story_test.dart' show RecordingModel, event;
import 'support/library_commands.dart';
import 'support/library_server.dart';

class _Model extends RecordingModel {
  final writes = <Json>[];
  final roles = <(String, Json)>[];
  String? fail, forge;
  Completer<void>? hold, started;
  @override
  Future<RoleResult> performRole(String role, Json input) async {
    roles.add((role, input));
    if (role == 'style' && hold != null) {
      started!.complete();
      await hold!.future;
    }
    if (role == fail) throw TimeoutException('超时');
    if (role == forge) {
      return const RoleResult([
        {'quote': '虚构的原句', 'note': '疑点', 'source': 'other'},
      ]);
    }
    final result = await super.performRole(role, input);
    if (role == 'plan' && input['count'] == 10) {
      result.rows[7] = {
        'title': '师父现身',
        'actors': ['师父'],
        'requires': '查明旧案',
        'outcomes': ['主角发现师父假死'],
      };
    }
    return result;
  }

  @override
  Future<ModelDraft> write(
    Json context,
    String instruction, {
    bool edit = false,
  }) async {
    writes.add(context);
    if (fail == 'write') throw TimeoutException('超时');
    return ModelDraft(
      '开端',
      edit ? '新句' : '林舟走到了码头。',
      usage: const {'totalTokens': 11},
    );
  }
}

void main() {
  const w = 'work-a';
  late Directory root;
  late SqliteLibrary db;
  late Database sql;
  late LibraryService service;
  late _Model model;
  int serial = 0;
  void open() {
    db = SqliteLibrary.open(
      Directory('${root.path}/data'),
      onOpen: (v) => sql = v,
    );
    service = LibraryService(db, model: model);
  }

  void restart() {
    db.close();
    open();
  }

  setUp(() async {
    root = Directory.systemTemp.createTempSync('s7-');
    model = _Model();
    open();
    await service.executeChange(createWork());
  });
  tearDown(() {
    db.close();
    root.deleteSync(recursive: true);
  });
  Future<Json> act(String op, [Json options = const {}]) =>
      service.executeChange(
        command(
          'cmd-${++serial}',
          db.revision,
          op,
          options,
          target: CommandTarget.work(w),
        ),
      );
  WorkflowRequest request(String kind, String id, [Json options = const {}]) =>
      WorkflowRequest.fromJson({
        'work': w,
        'id': id,
        'kind': kind,
        'revision': db.revision,
        'options': options,
      });
  Future<Json> go(WorkflowRequest q) async =>
      (await db.runWorkflow(q, service))['runs'].single;
  Future<Json> resume(String id) => go(request('resume', id));
  Json step(Json task, String role) =>
      (task['steps'] as List).singleWhere((r) => r['role'] == role);
  List<String> states(Json task) => [
    for (final s in task['steps']) s['status'],
  ];
  const dual = {
    'instruction': '来到码头',
    'reviews': ['continuity', 'style'],
  };
  const simple = {'instruction': '写一章', 'reviews': []};
  Matcher code(String c) =>
      throwsA(isA<LibraryFailure>().having((e) => e.code, 'code', c));

  test('十章只推演一次，候选无事实，选定后重启按原版写一章，拒绝无记忆', () async {
    final q = request('plan', 'series', {
      'first': 1,
      'count': 10,
      'instruction': '第八章揭示师父假死',
    });
    final task = await go(q);
    expect(states(task), ['completed'], reason: task.toString());
    final plans = step(task, 'plan')['output']['plans'] as List;
    expect(plans.map((p) => p['first']), List.generate(10, (i) => i + 1));
    expect(db.chosen(w, 1), isEmpty);
    expect(model.calls, isEmpty);
    expect(model.writes, isEmpty);
    await go(q);
    expect(model.roles, hasLength(1));
    expect(db.impacts(w)['versions'], hasLength(10));
    expect(plans[7]['outcomes'].single, '主角发现师父假死');
    await act('choosePlan', {'version': plans[7]['version']});
    await act('choosePlan', {'version': plans.first['version']});
    restart();
    final write = await go(request('write', 'draft', simple));
    expect(states(write), ['completed'], reason: write.toString());
    expect(
      model.writes.single['selectedPlans'].single['version'],
      plans.first['version'],
    );
    expect(jsonEncode(model.writes.single), isNot(contains('师父假死')));
    expect(model.roles, hasLength(1));
    expect(model.calls, isEmpty);
    await act('rejectProposal', {'proposalId': write['proposal']});
    expect((await db.load()).work(w).chapters, isEmpty);
    expect(
      db.workflows(w, task: 'draft')['runs'].single['decision'],
      'rejected',
    );
  });

  test('独立审查失败，重启只重试文笔，保存后补建失败不重复写入', () async {
    model.fail = 'style';
    final q = request('write', 'draft', dual);
    final task = await go(q);
    expect(states(task), [
      'completed',
      'completed',
      'failed',
    ], reason: task.toString());
    expect(db.revision, 2);
    expect(
      step(task, 'continuity')['output']['notes'].single['quote'],
      '林舟走到了码头。',
    );
    expect(step(task, 'style')['input']['data'].containsKey('sources'), false);
    expect(
      step(task, 'write')['writing']['attempts'].single['usage']['totalTokens'],
      11,
    );
    expect(states(await go(q)), states(task));
    restart();
    model.fail = null;
    final done = await resume('draft');
    expect(states(done), List.filled(3, 'completed'), reason: done.toString());
    expect(model.roles.map((r) => r.$1), ['continuity', 'style', 'style']);
    expect(model.roles.last.$2, model.roles[1].$2);
    expect(step(done, 'style')['calls'].map((r) => r['status']).toList(), [
      'failed',
      'completed',
    ]);
    expect(step(done, 'style')['calls'].first['usage'], isNull);
    expect(step(done, 'write')['calls'].single['usage']['totalTokens'], 11);
    expect(model.writes, hasLength(1));
    expect(db.revision, 2);
    await act('acceptProposal', {'proposalId': task['proposal']});
    expect(db.covered(w), 0);
    final heads = (await db.load()).work(w).currentHeads;
    model.run = (c) => throw StateError('中断');
    final first = await go(request('memory', 'remember'));
    expect(states(first), ['failed', 'waiting']);
    expect((await db.load()).work(w).currentHeads, heads);
    restart();
    model.run = (c) => [event(c.body)];
    final memory = await resume('remember');
    expect(states(memory), [
      'completed',
      'completed',
    ], reason: memory.toString());
    expect(step(memory, 'memory')['chapters'], hasLength(2));
    expect(step(memory, 'memory')['calls'], hasLength(2));
    expect(step(memory, 'impact')['output']['modelCalls'], 0);
    await resume('remember');
    expect((await db.load()).work(w).currentHeads, heads);
    expect(model.calls, hasLength(2));
    expect(model.writes, hasLength(1));
    expect(db.covered(w), 1);
  });

  test('改稿只发送替换结果给文笔角色，历史证据可核对，精确查询不调用模型', () async {
    await act('createChapter', {'chapterId': 'c', 'title': '开篇'});
    await act('saveChapter', {'chapterId': 'c', 'body': '左旧句右'});
    await act('rebuildMemory');
    db.inspectPoint(w, 1);
    expect(model.roles, isEmpty);
    expect(model.writes, isEmpty);
    final task = await go(
      request('edit', 'edit', {
        'chapterId': 'c',
        'start': 1,
        'end': 3,
        'instruction': '改句',
        'reviews': ['style'],
      }),
    );
    expect(states(task), ['completed', 'completed'], reason: task.toString());
    expect(model.roles.single.$2['candidate'], '新句');
    expect(task['candidate'], '左新句右');
    await act('acceptProposal', {'proposalId': task['proposal']});
    expect((await db.load()).work(w).chapters.single.body, '左新句右');
    await act('rebuildMemory');
    final write = await go(request('write', 'next', simple));
    final review = await go(
      request('review', 'r', {
        'proposalId': write['proposal'],
        'reviews': ['continuity'],
      }),
    );
    final check = step(review, 'continuity');
    expect(
      check['input']['data']['sources'][check['output']['notes']
          .single['source']],
      isNotNull,
    );
    expect(model.writes, hasLength(2));
  });

  test('审查期间拒绝提案，迟到结果失效，重复编号和跨作品重试被拒绝', () async {
    model.started = Completer();
    model.hold = Completer();
    final running = go(request('write', 'draft', dual));
    await model.started!.future.timeout(const Duration(seconds: 3));
    final task = db.workflows(w, task: 'draft')['runs'].single;
    await act('rejectProposal', {'proposalId': task['proposal']});
    model.hold!.complete();
    final done = await running;
    expect(step(done, 'style')['status'], 'stale');
    expect(step(done, 'style')['output'], isNull);
    await expectLater(
      go(request('write', 'draft', simple)),
      code('request_conflict'),
    );
    await service.executeChange(createWork(db.revision, 'b'));
    await expectLater(
      go(
        WorkflowRequest.fromJson({
          ...request('resume', 'draft').data,
          'work': 'b',
        }),
      ),
      code('target_missing'),
    );
  });

  test('伪造审查证据不能落库，来源换版后重试不调用模型', () async {
    model.forge = 'continuity';
    final task = await go(request('write', 'draft', dual));
    expect(states(task), ['completed', 'failed', 'completed']);
    expect(step(task, 'continuity')['output'], isNull);
    await act('createChapter', {'chapterId': 'other', 'title': '手写'});
    model.forge = null;
    expect(step(await resume('draft'), 'continuity')['status'], 'stale');
    expect(model.roles, hasLength(2));
  });

  test('写作失败后重启保留原快照，步骤进度不推进业务修订', () async {
    model.fail = 'write';
    final first = await go(request('write', 'writer', simple));
    expect(states(first), ['failed']);
    final snapshot = step(first, 'write')['writing']['snapshot']['id'];
    expect(db.revision, 1);
    restart();
    model.fail = null;
    final done = await resume('writer');
    expect(states(done), ['completed']);
    expect(step(done, 'write')['writing']['snapshot']['id'], snapshot);
    expect(model.writes.first, model.writes.last);
    expect((await db.load()).work(w).proposals, hasLength(1));
  });

  test('运行中退出的步骤被标为中断，重放已完成提案不重复写作', () async {
    model.fail = 'style';
    await go(request('write', 'writer', dual));
    sql.execute(
      "UPDATE creative_steps SET status='running' WHERE role='style'",
    );
    restart();
    expect(
      db.workflows(w, task: 'writer')['runs'].single['steps'].last['status'],
      'interrupted',
    );
    model.fail = null;
    expect(states(await resume('writer')), List.filled(3, 'completed'));
    expect(model.writes, hasLength(1));
  });

  test('本机 HTTP 规划、只读回看、重复请求和校验', () async {
    final input = request('plan', 'trial', {
      'first': 30,
      'count': 1,
      'instruction': '师父假死',
    }).data;
    db.close();
    final server = await LibraryAgentProcess.start(root, fixture: true);
    try {
      final result = await server.request('/v3/workflow', body: input);
      expect(result.$1, 200, reason: jsonEncode(result.$2));
      expect(result.$2['runs'].single['steps'].single['status'], 'completed');
      final again = await server.request('/v3/workflow', body: input);
      expect(again.$2, result.$2);
      final report = await server.request('/v3/workflow?work=$w');
      expect(
        report.$2['runs'].single['steps'].single.containsKey('input'),
        false,
      );
      final invalid = await server.request(
        '/v3/workflow',
        body: {
          ...input,
          'options': {'first': 30, 'count': 0, 'instruction': '测试'},
        },
      );
      expect(invalid.$1, 400);
      final draft = await server.request(
        '/v3/workflow',
        body: {
          'work': w,
          'revision': result.$2['revision'],
          'kind': 'write',
          'id': 'flow-draft',
          'options': dual,
        },
      );
      expect(draft.$1, 200);
      final generated = draft.$2['runs'].single;
      expect(
        states(generated),
        List.filled(3, 'completed'),
        reason: generated.toString(),
      );
      final accept = command(
        'accept-workflow',
        draft.$2['revision'],
        'acceptProposal',
        {'proposalId': generated['proposal']},
        target: CommandTarget.work(w),
      ).toV3();
      final saved = await server.request('/v3/action', body: accept);
      expect(saved.$1, 200);
      final replay = await server.request('/v3/action', body: accept);
      expect(replay.$2['reused'], true);
      final memory = await server.request(
        '/v3/workflow',
        body: {
          'work': w,
          'revision': saved.$2['revision'],
          'kind': 'memory',
          'id': 'flow-mem',
          'options': {},
        },
      );
      expect(memory.$2['covered'], 1);
      final review = await server.request(
        '/v3/workflow?work=$w&task=flow-draft',
      );
      expect(review.$2['runs'].single['decision'], 'accepted');
    } finally {
      await server.stop();
      open();
    }
  });

  test('补建只重试缺口，后续起草中断后复用选材，避免重复读取', () async {
    for (final n in [1, 2]) {
      await act('createChapter', {'chapterId': 'c$n', 'title': '章节$n'});
      await act('saveChapter', {'chapterId': 'c$n', 'body': '第$n章原文'});
    }
    model.run = (c) {
      if (c.number == 2) throw TimeoutException('中断');
      return [event(c.body, subject: c.chapterId)];
    };
    final pending = await go(request('memory', 'mem'));
    expect(states(pending), ['failed', 'waiting']);
    expect(db.covered(w), 1);
    restart();
    model.run = (c) => [event(c.body, subject: c.chapterId)];
    final done = await resume('mem');
    expect(states(done), ['completed', 'completed']);
    expect(model.calls.map((c) => c.number), [1, 2, 2]);
    model.fail = 'write';
    final draft = await go(request('write', 'retry', simple));
    expect(states(draft), ['failed']);
    restart();
    model.fail = null;
    final fresh = await resume('retry');
    expect(states(fresh), ['completed']);
    expect(step(fresh, 'write')['calls'].map((r) => r['purpose']).toList(), [
      'selection',
      'generation',
      'generation',
    ]);
  });
  test('推演预算超限不调用模型，角色清单和重试参数严格受控', () async {
    final over = await go(
      request('plan', 'big', {
        'first': 1,
        'count': 1,
        'instruction': '文' * 32001,
      }),
    );
    expect(states(over), ['failed']);
    expect(step(over, 'plan')['calls'], isEmpty);
    expect(model.roles, isEmpty);
    expect(
      () => request('resume', 'big', {'instruction': '追加'}),
      throwsFormatException,
    );
    expect(
      () => request('write', 'bad', {
        'instruction': '继续',
        'reviews': ['write'],
      }),
      throwsFormatException,
    );
    expect(
      () => request('write', 'bad', {
        'instruction': '继续',
        'reviews': ['style', 'style'],
      }),
      throwsFormatException,
    );
    expect(db.revision, 1);
  });
  test('模拟供应商 HTTP 核对规划和两类审查的实际输入及用量', () async {
    final sent = <Json>[];
    final client = MockClient((r) async {
      final messages = jsonDecode(r.body)['messages'] as List;
      final content = messages.firstWhere(
        (m) => m['role'] == 'user',
      )['content'];
      final prompt = content is String
          ? content
          : (content as List).map((v) => v['text']).join();
      final input = jsonDecode(prompt) as Json;
      sent.add(input);
      final plan = input.containsKey('first');
      return http.Response.bytes(
        utf8.encode(
          jsonEncode({
            'id': 'test',
            'object': 'chat.completion',
            'created': 1,
            'model': 'deepseek-flash',
            'choices': [
              {
                'index': 0,
                'message': {
                  'role': 'assistant',
                  'content': jsonEncode({
                    'rows': [
                      if (plan)
                        {
                          'title': '假死',
                          'actors': ['师父'],
                          'requires': '',
                          'outcomes': ['主角误信'],
                        }
                      else
                        {'quote': '林舟', 'note': '检查', 'source': ''},
                    ],
                  }),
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
        ),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    addTearDown(client.close);
    final live = LibraryService(
      db,
      model: DeepSeekNovelModel(
        Genkit(
          isDevEnv: false,
          plugins: [deepSeek(apiKey: 'fixture', httpClient: client)],
        ),
      ),
    );
    final plan = await db.runWorkflow(
      request('plan', 'p', {'first': 30, 'count': 1, 'instruction': '推演假死'}),
      live,
    );
    expect(
      plan['runs'].single['steps'].single['status'],
      'completed',
      reason: plan.toString(),
    );
    expect(sent.single, plan['runs'].single['steps'].single['input']['data']);
    final draft = await go(request('write', 'w', simple));
    final reviews = await db.runWorkflow(
      request('review', 'rev', {
        'proposalId': draft['proposal'],
        'reviews': ['style', 'continuity'],
      }),
      live,
    );
    final task = reviews['runs'].single;
    expect(states(task), ['completed', 'completed'], reason: task.toString());
    for (final role in reviewRoles) {
      final s = step(task, role);
      expect(
        sent.singleWhere(
          (v) =>
              v.containsKey('candidate') &&
              v.containsKey('sources') == (role == 'continuity'),
        ),
        s['input']['data'],
      );
      expect(s['usage'], isNotEmpty);
      expect(s['input']['data'].containsKey('sources'), role == 'continuity');
      expect(s['calls'].single['status'], 'completed');
    }
    expect(sent, hasLength(3));
  });
}
