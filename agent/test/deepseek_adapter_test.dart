import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import '../tool/s8_live.dart' show SmokeMeter;
import 'support/library_commands.dart';
import 'support/model_baseline.dart';

const flash = 'deepseek-flash', pro = 'deepseek-v4-pro';
const marker = 'PRIVATE_REASONING_CANARY', secret = 'PRIVATE_KEY_CANARY';
const draft = '{"title":"渡口","body":"林舟登船。"}';
const counters = {
  'prompt_tokens': 100,
  'completion_tokens': 40,
  'total_tokens': 140,
  'completion_tokens_details': {'reasoning_tokens': 27, 'debug': marker},
  'prompt_cache_hit_tokens': 60,
  'prompt_cache_miss_tokens': 40,
  'secret': secret,
};

SettingsPreview preview(Json roles) => deepSeekSettings().preview(
  SettingsPreviewRequest.fromJson({
    'kind': 'settings',
    'temporary': {'roles': roles},
  }),
);

http.Response reply({
  String content = draft,
  String reason = 'stop',
  int status = 200,
  Json? usage = counters,
  String model = 'response-alias',
}) => http.Response.bytes(
  utf8.encode(
    jsonEncode({
      'model': model,
      'system_fingerprint': 'fp_test',
      'usage': ?usage,
      'choices': [
        {
          'index': 0,
          'finish_reason': reason,
          'message': {
            'role': 'assistant',
            'content': content,
            'reasoning_content': marker,
            'extra': secret,
          },
        },
      ],
      'error': {'message': '$marker $secret'},
    }),
  ),
  status,
  headers: {'content-type': 'application/json', 'x-debug': marker},
);

void clean(String text) {
  for (final token in [marker, secret, 'reasoning_content']) {
    expect(text, isNot(contains(token)));
  }
}

void main() {
  late List<Json> sent, records;
  late Future<http.Response> Function(Json) respond;
  late MockClient client;
  setUp(() {
    sent = [];
    records = [];
    respond = (_) async => reply();
    client = MockClient((r) async {
      final body = jsonDecode(utf8.decode(r.bodyBytes)) as Json;
      sent.add(body);
      return respond(body);
    });
    addTearDown(client.close);
  });
  DeepSeekNovelModel adapter(Json roles) => DeepSeekNovelModel(
    apiKey: secret,
    client: client,
    preview: preview(roles),
    onAttempt: records.add,
  );

  test('12 个角色各自按独立输出上限、模型和模式发出，消息与 S1 基线相同', () async {
    final baseline = await captureBaseline();
    final roles = <String, dynamic>{};
    for (final (i, role) in ModelRole.values.indexed) {
      roles[role.name] = {
        'provider': 'deepseek',
        'model': i.isEven ? pro : flash,
        'thinking': ThinkingMode.values[i % 4].name,
        'maxOutputTokens': 101 + i,
      };
    }
    final sent = await captureBaseline(preview: preview(roles));
    expect(sent.keys, unorderedEquals(roles.keys));
    for (final e in sent.entries) {
      final p = roles[e.key];
      final on = p['thinking'] != 'off';
      expect(e.value['messagesSha256'], baseline[e.key]!['messagesSha256']);
      expect(e.value['options'], {
        'model': p['model'],
        'max_tokens': p['maxOutputTokens'],
        'thinking': {'type': on ? 'enabled' : 'disabled'},
        if (on) 'reasoning_effort': p['thinking'],
        'response_format': {'type': 'json_object'},
      }, reason: e.key);
    }
  });

  for (final model in [flash, pro]) {
    for (final mode in ['off', 'low', 'high', 'max']) {
      test('$model $mode 的实际请求、响应身份、思考与缓存计数', () async {
        final on = mode != 'off';
        final a = adapter({
          'write': {
            'provider': 'deepseek',
            'model': model,
            'thinking': mode,
            if (on && model == flash) 'topP': 0.95,
            if (!on && model == pro) 'topP': 0.01,
            if (!on && model == flash) 'temperature': 1.1,
            'maxOutputTokens': 537,
          },
        });
        final output = await a.write({}, '登船');
        final wire = {...sent.single}..remove('messages');
        expect(wire, {
          'model': model,
          'thinking': {'type': on ? 'enabled' : 'disabled'},
          if (on) 'reasoning_effort': mode,
          if (on && model == flash) 'top_p': 0.95,
          if (!on && model == pro) 'top_p': 0.01,
          if (!on && model == flash) 'temperature': 1.1,
          'response_format': {'type': 'json_object'},
          'max_tokens': 537,
        });
        expect(output.body, '林舟登船。');
        expect(output.usage, records.single);
        final usage = {...output.usage}..remove('attempt');
        expect(ModelUsage.fromJson(usage).data['reasoningTokens'], 27);
        expect(usage['totalTokens'], 140);
        expect(usage['cachedInputTokens'], 60);
        expect(usage['uncachedInputTokens'], 40);
        expect(
          usage['estimatedCost'],
          closeTo((model == flash ? 402.4 : 1458) / 1000000, 1e-12),
        );
        expect(usage['cost'], isNull);
        final meta = output.usage['attempt'];
        expect(meta['request'], wire);
        expect(meta['responseModel'], 'response-alias');
        expect(meta['systemFingerprint'], 'fp_test');
        expect(meta['elapsedMs'], greaterThanOrEqualTo(0));
        expect(meta['queueMs'], greaterThanOrEqualTo(0));
        expect(meta['status'], 'completed');
        clean(jsonEncode(output.usage));
      });
    }
  }

  test('非思考温度 0 和 2、有效 topP 上界、最小输出值不被 SDK 改写', () async {
    for (final fields in <Json>[
      {'temperature': 0},
      {'temperature': 2},
      {'thinking': 'low', 'topP': 1},
      {'provider': 'deepseek', 'model': pro, 'topP': 1},
    ]) {
      await adapter({
        'write': {...fields, 'maxOutputTokens': 1},
      }).write({}, '登船');
      expect(sent.last['max_tokens'], 1);
      expect(sent.last['top_p'], fields['topP']);
      expect(sent.last['temperature'], fields['temperature']);
    }
  });

  test('未验证的环境别名保留关闭请求，不推断价格或能力', () async {
    final model = DeepSeekNovelModel(
      client: client,
      apiKey: secret,
      modelName: 'existing-alias',
    );
    final result = await model.write({}, '登船');
    expect(sent.single['model'], 'existing-alias');
    expect(sent.single['thinking'], {'type': 'disabled'});
    expect(result.usage['estimatedCost'], isNull);
    expect(
      deepSeekSettings(serviceModel: 'existing-alias')
          .preview(
            SettingsPreviewRequest.fromJson({
              'kind': 'settings',
              'temporary': {
                'roles': {
                  'write': {'thinking': 'high'},
                },
              },
            }),
          )
          .valid,
      isFalse,
    );
  });

  test('非法参数、未知地址、无密钥、伪造能力与缺少角色均零请求', () async {
    for (final fields in <Json>[
      {'thinking': 'high', 'temperature': 0.2},
      {'topP': 1},
      {'thinking': 'max', 'topP': 0.9499},
      {'provider': 'deepseek', 'model': pro, 'thinking': 'low', 'topP': 1},
      {'provider': 'deepseek', 'model': pro, 'topP': 0.5, 'temperature': 1},
      {'provider': 'deepseek', 'model': 'missing'},
      {'maxOutputTokens': 8193},
      {'timeoutMs': 90001},
      {'thinking': 'xhigh'},
      {'apiKey': 'x'},
      {'baseUrl': 'https://invalid.invalid'},
      {'top_p': 1},
    ]) {
      expect(
        () => adapter({'write': fields}),
        throwsFormatException,
        reason: fields.toString(),
      );
    }
    expect(
      () => DeepSeekNovelModel(client: client, apiKey: ' '),
      throwsFormatException,
    );
    final forged = jsonDecode(jsonEncode(preview({})));
    forged['roles'][0]['capabilityVersion'] = 'other';
    expect(
      () => DeepSeekNovelModel(
        client: client,
        apiKey: secret,
        preview: SettingsPreview.fromJson(forged),
      ),
      throwsFormatException,
    );
    final limited = deepSeekSettings().preview(
      SettingsPreviewRequest.fromJson({'kind': 'plan', 'work': 'A'}),
    );
    final model = DeepSeekNovelModel(
      client: client,
      apiKey: secret,
      preview: limited,
    );
    await expectLater(model.write({}, '登船'), throwsFormatException);
    final params = limited.roles.single.parameters;
    const url = 'https://api.deepseek.com/chat/completions';
    for (final (uri, extra) in <(String, Json)>[
      ('https://invalid.invalid/chat/completions', {}),
      ('$url?key=test', {}),
      (url, {'unknown': true}),
      (
        url,
        {
          'thinking': {'type': 'enabled'},
        },
      ),
      (url, {'tools': []}),
      (
        url,
        {
          'messages': [
            {'role': 'user', 'content': 'A', 'reasoning_content': marker},
          ],
        },
      ),
      (
        url,
        {
          'messages': [
            {'role': 'user', 'content': 'a' * 1000000},
          ],
        },
      ),
    ]) {
      final r = http.Request('POST', Uri.parse(uri))
        ..body = jsonEncode({
          'model': flash,
          'thinking': {'type': 'disabled'},
          'max_tokens': 4096,
          'response_format': {'type': 'json_object'},
          'messages': [
            {'role': 'user', 'content': 'test'},
          ],
          ...extra,
        });
      expect(() => validateDeepSeekRequest(r, params), throwsFormatException);
    }
    expect(sent, isEmpty);
  });

  test('待审批烟测清单只经过 MockClient，四组消息完全相同，思考不扩容', () async {
    const path = 'tool/model_settings/s2-smoke.json';
    final file = File(path).existsSync() ? File(path) : File('../$path');
    final plan = jsonDecode(file.readAsStringSync()) as Json;
    expect(plan['status'], 'planOnly');
    expect(plan['approval'], isNull);
    expect(plan['budget'], isNull);
    expect(plan['retries'], 0);
    expect(plan['role'], 'write');
    for (final row in plan['cases'] as List) {
      final model = adapter({
        'write': {...plan['fixed'] as Json, ...row as Json},
      });
      final warning = model.forRole(ModelRole.write).outputWarning;
      expect(warning, row['thinking'] == 'off' ? isNull : contains('4096'));
      await model.write(plan['context'], plan['instruction']);
      expect(sent.last['model'], row['model']);
      expect(sent.last['max_tokens'], 4096);
      expect(sent.last['messages'], sent.first['messages']);
      expect(sent.last.containsKey('temperature'), isFalse);
      expect(sent.last.containsKey('top_p'), isFalse);
    }
    expect(sent.map((r) => [r['model'], r['reasoning_effort']]), [
      [flash, null],
      [flash, 'high'],
      [pro, null],
      [pro, 'high'],
    ]);
  });

  test('输入按 UTF-16 实测边界，记忆仅量章输入，越界零请求', () async {
    const task = '林舟🚢';
    final units = taskUnits('proposeChapter', {}, task);
    final chapter = ChapterInput(
      workId: 'A',
      chapterId: 'c1',
      versionId: 'v1',
      title: '渡口',
      number: 1,
      body: task,
      previousId: null,
      state: {},
    );
    for (final offset in [-1, 0]) {
      final m = adapter({
        'write': {'inputLimitUnits': units + offset},
        'memory': {'inputLimitUnits': chapter.units + offset},
      });
      if (offset < 0) {
        await expectLater(m.write({}, task), throwsFormatException);
        await expectLater(m.extractChapter(chapter), throwsFormatException);
        expect(sent, isEmpty);
      } else {
        await m.write({}, task);
        respond = (_) async => reply(content: '{"events":[]}');
        await m.extractChapter(chapter);
        expect(sent, hasLength(2));
      }
    }
  });

  test('并发双审查返回逆序，用量和响应不串用，跨轮不回传推理', () async {
    final gate = Completer<void>();
    respond = (body) async {
      if (body['model'] == flash) {
        await gate.future;
      } else {
        gate.complete();
      }
      return reply(content: '{"rows":[]}', model: 'reply-${body['model']}');
    };
    final m = adapter({
      'style': {'provider': 'deepseek', 'model': pro, 'thinking': 'low'},
      'continuity': {'thinking': 'high'},
    });
    final results = await Future.wait([
      m.performRole('continuity', {}),
      m.performRole('style', {}),
    ]);
    expect(results.first.usage['attempt']['responseModel'], 'reply-$flash');
    expect(results.last.usage['attempt']['responseModel'], 'reply-$pro');
    expect(results.first.usage['attempt']['sequence'], 1);
    expect(results.last.usage['attempt']['sequence'], 2);
    respond = (_) async => reply(usage: null);
    final first = await m.discussWithUsage({}, '信呢？');
    expect(first.usage.keys, ['attempt']);
    await m.discuss({
      'discussionMessages': [first.body],
    }, '继续');
    clean(jsonEncode([sent, records]));
  });

  test('短超时只记一次，迟到响应不会补交或重发', () async {
    final late = Completer<http.Response>();
    respond = (_) => late.future;
    final m = adapter({
      'write': {'timeoutMs': 100},
    });
    await expectLater(m.write({}, '登船'), throwsA(isA<DeepSeekFailure>()));
    expect(records.single['attempt']['status'], 'timeout');
    late.complete(reply());
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(records, hasLength(1));
    expect(sent, hasLength(1));
    clean(jsonEncode(records));
  });

  group('隔离 SQLite 与导出', () {
    late Directory dir;
    late SqliteLibrary db;
    late SmokeMeter meter;
    late File trace;
    late LibraryService service;
    const w = 'work-a';
    final log = <String>[];

    Future<Json> run(
      String id, {
      String kind = 'write',
      List<String> reviews = const [],
    }) async {
      final result = await runZoned(
        () => db.runWorkflow(
          WorkflowRequest.fromJson({
            'id': id,
            'work': w,
            'kind': kind,
            'revision': db.revision,
            'options': <String, dynamic>{
              if (kind == 'write') ...{
                'instruction': '让林舟登船',
                'reviews': reviews,
              },
            },
          }),
          service,
        ),
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => log.add(line),
        ),
      );
      return result['runs'].single;
    }

    Future<Json> act(String id, String op, Json payload) =>
        service.executeChange(
          command(id, db.revision, op, payload, target: CommandTarget.work(w)),
        );
    setUp(() async {
      log.clear();
      dir = Directory.systemTemp.createTempSync('s2-transport-');
      db = SqliteLibrary.open(dir);
      trace = File('${dir.path}/trace.jsonl');
      meter = SmokeMeter(trace, client);
      final model = DeepSeekNovelModel(
        client: meter,
        apiKey: secret,
        preview: preview({
          'write': {
            'provider': 'deepseek',
            'model': pro,
            'thinking': 'high',
            'maxOutputTokens': 3072,
          },
          'continuity': {'thinking': 'low'},
          'memory': {'temperature': 0.2},
        }),
        onAttempt: (record) {
          records.add(record);
          meter.record(record);
        },
      );
      service = LibraryService(db, model: model);
      await service.executeChange(createWork());
    });
    tearDown(() async {
      try {
        clean(jsonEncode([log, records, (await db.load()).toJson(), sent]));
        for (final file in dir.listSync(recursive: true).whereType<File>()) {
          clean(utf8.decode(file.readAsBytesSync(), allowMalformed: true));
        }
      } finally {
        db.close();
        meter.close();
        dir.deleteSync(recursive: true);
      }
    });

    test('响应仅保留正文，提案、调用详情及旧 S8 导出与实际参数一致', () async {
      final report = await run('valid');
      final step = report['steps'].single;
      expect(step['status'], 'completed', reason: report.toString());
      final proposal = db.proposal(w, report['proposal']).proposal;
      expect(proposal.body, '林舟登船。');
      expect(proposal.provider, 'deepseek/$pro');
      expect(proposal.usage['generation']['reasoningEffort'], 'high');
      expect(proposal.usage['generation']['maxTokens'], 3072);
      expect(step['writing']['snapshot']['provider'], proposal.provider);
      expect(
        step['writing']['attempts'].single['usage']['reasoningTokens'],
        27,
      );
      final exported = jsonDecode(trace.readAsLinesSync().single);
      expect(exported['request']['thinking'], {'type': 'enabled'});
      expect(exported['request']['reasoning_effort'], 'high');
      expect(exported['usage']['reasoningTokens'], 27);
      expect(exported['request'].containsKey('messages'), isFalse);
      expect(trace.readAsStringSync(), isNot(contains('林舟')));
      clean(jsonEncode([report, db.workflows(w, task: 'valid')]));
      final replay = await db.runWorkflow(
        WorkflowRequest.fromJson(report['request']),
        service,
      );
      expect(replay['runs'].single['proposal'], report['proposal']);
      expect(sent, hasLength(1));
    });

    for (final (id, response, status) in <(String, http.Response, String)>[
      ('length', reply(reason: 'length'), 'incomplete'),
      ('blank', reply(content: '  '), 'invalid_response'),
      ('json', reply(content: 'prefix $draft'), 'invalid_response'),
      ('schema', reply(content: '{"title":"渡口"}'), 'invalid_output'),
      (
        'credential',
        reply(content: '{"title":"x","body":"$secret"}'),
        'invalid_response',
      ),
      ('rate', reply(status: 429), 'http_429'),
      ('forbidden', reply(status: 403), 'http_403'),
      ('redirect', reply(status: 302), 'http_302'),
    ]) {
      test('$id 失败仅一次，保留可得用量，未落提案也不隐式切换模型', () async {
        respond = (_) async => response;
        final report = await run(id);
        final step = report['steps'].single;
        expect(step['status'], 'failed');
        expect(report['proposal'], isNull);
        expect((await db.load()).works.single.proposals, isEmpty);
        expect(db.revision, 1);
        expect(sent.single['model'], pro);
        expect(records.single['attempt']['status'], status);
        final call = step['calls'].single;
        expect(call['status'], 'failed');
        expect(call['usage']['outputTokens'], 40);
        expect(
          step['writing']['attempts'].single['usage']['attempt']['status'],
          status,
        );
        clean(jsonEncode([report, db.workflows(w, task: id)]));
        expect(jsonDecode(trace.readAsLinesSync().single)['status'], status);
      });
    }

    test('模型无用量或底层错误不伪造计数，日志不带异常原文', () async {
      respond = (_) async => throw http.ClientException('$secret $marker');
      final report = await run('transport');
      expect(report['steps'].single['status'], 'failed');
      expect(sent, hasLength(1));
      expect(records.single['attempt']['status'], 'transport');
      expect(records.single.containsKey('outputTokens'), isFalse);
      expect(records.single.containsKey('estimatedCost'), isFalse);
      clean(jsonEncode(report));
    });

    test('坏审查来源不能产生有效意见，独立写作产物保留', () async {
      respond = (body) async => body['model'] == pro
          ? reply()
          : reply(
              content: jsonEncode({
                'rows': [
                  {'note': '检查', 'quote': '林舟', 'source': 'not-in-input'},
                ],
              }),
            );
      final report = await run('review', reviews: ['continuity']);
      expect(report['steps'].map((s) => s['status']), ['completed', 'failed']);
      expect(report['steps'].last['output'], isNull);
      expect(sent.last['reasoning_effort'], 'low');
      expect(db.covered(w), 0);
      clean(jsonEncode(report));
    });

    test('坏引文不发布记忆，不改变原文，保留提取尝试用量', () async {
      await act('create', 'createChapter', {'chapterId': 'c1', 'title': '渡口'});
      await act('save', 'saveChapter', {
        'chapterId': 'c1',
        'body': '林舟仍持有密封信。',
      });
      respond = (_) async => reply(
        content: jsonEncode({
          'events': [
            {
              'subject': '林舟',
              'property': '持有',
              'value': '信',
              'observer': '',
              'operation': 'set',
              'actors': ['林舟'],
              'dependencies': [],
              'quote': '原文不存在',
              'ordinal': 1,
            },
          ],
        }),
      );
      final report = await run('bad-evidence', kind: 'memory');
      final step = report['steps'].first;
      expect(step['status'], 'failed');
      expect(step['calls'].single['usage']['inputTokens'], 100);
      expect(records.single['attempt']['status'], 'invalid_output');
      expect(db.covered(w), 0);
      expect(db.story(w, 1)['node'], isNull);
      expect((await db.load()).works.single.chapters.single.body, '林舟仍持有密封信。');
      clean(jsonEncode(report));
    });

    test('选材和写作使用不同模型，必读全文在预算不足时拒绝生成', () async {
      await service.executeChange(createLibrary(db.revision));
      final links = <Json>[];
      for (final required in [false, true]) {
        final key = required ? 'required' : 'optional';
        final cmd = saveDocument(
          db.revision,
          documentId: key,
          body: required ? '必读原文' * 1000 : '可选资料',
        );
        final spec = cmd.payload;
        await service.executeChange(
          command(key, db.revision, 'saveDocument', {
            ...spec,
            'version': {
              ...spec['version'] as Json,
              'description': '渡口',
              'tags': <String>[],
              'alwaysRead': required,
            },
          }, target: cmd.target),
        );
      }
      links.add({
        'libraryId': 'library-a',
        'versions': {'required': 'v1', 'optional': 'v1'},
      });
      await act('links', 'setKnowledgeLinks', {'links': links});
      respond = (body) async =>
          body['model'] == flash ? reply(content: '{"keys":[]}') : reply();
      final low = LibraryService(
        db,
        model: adapter({
          'write': {'inputLimitUnits': 3000},
        }),
      );
      final original = service;
      service = low;
      final failed = await run('over');
      expect(failed['steps'].single['status'], 'failed');
      expect(sent, hasLength(1));
      expect(jsonEncode(sent.single), isNot(contains('必读原文')));
      expect((await db.load()).works.single.proposals, isEmpty);
      service = original;
      final valid = await run('under');
      expect(valid['steps'].single['status'], 'completed');
      expect(sent.map((b) => b['model']), [flash, flash, pro]);
      expect(jsonEncode(sent.last), contains('必读原文'));
      expect(jsonEncode(sent.last), isNot(contains('可选资料')));
    });
  });
}
