import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:novel_agent/src/harness/ledger.dart' show Denied;
import 'package:novel_agent/src/harness/protocol.dart' show digest;
import 'package:novel_agent/src/openai_responses.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import '../../tool/openai_l0.dart' as lab;

const secret = 'test-openai-key';
const private = 'PRIVATE_REASONING';
Json bill() => {
  'input_tokens': 600,
  'output_tokens': 200,
  'total_tokens': 800,
  'input_tokens_details': <String, dynamic>{
    'cached_tokens': 100,
    'cache_write_tokens': 200,
  },
  'output_tokens_details': {'reasoning_tokens': 90},
};
Json generated(String model) => {
  'id': 'resp_${model == OpenAiWriter.sol.id ? 1 : 2}',
  'model': model,
  'object': 'response',
  'service_tier': 'default',
  'status': 'completed',
  'store': false,
  'tools': [],
  'reasoning': {'effort': 'high'},
  'usage': bill(),
  'output': <Json>[
    {'type': 'reasoning', 'summary': private},
    {
      'type': 'message',
      'role': 'assistant',
      'status': 'completed',
      'content': [
        {
          'type': 'output_text',
          'text': jsonEncode({
            'title': '渡口',
            'body': model == OpenAiWriter.sol.id ? '船靠岸了。' : '船到了。',
          }),
        },
      ],
    },
  ],
};

void main() {
  late Json plan;
  setUpAll(() async {
    plan = await lab.planOpenAi();
  });
  test('工作区许可与预算、核价和时限绑定，旧计划摘要不能授权', () {
    final now = DateTime.utc(2026, 12, 30);
    final a = {
      'approve': lab.approvalId(plan),
      'maxMicroUsd': 307200,
      'standardRatesVerified': true,
      'countsAndGenerations': true,
      'checkedUtc': now.toIso8601String(),
    };
    void check(Json diff, [DateTime? date]) =>
        lab.verifyApproval(plan, jsonEncode({...a, ...diff}), date ?? now);
    check({});
    for (final diff in <Json>[
      {'approve': digest(plan)},
      {'maxMicroUsd': 2200000},
      {'maxMicroUsd': 320000},
      {'countsAndGenerations': false},
      {'standardRatesVerified': false},
      {'host': 'override'},
    ]) {
      expect(() => check(diff), throwsA(anything));
    }
    expect(
      () => check({}, now.add(const Duration(minutes: 10))),
      throwsA(isA<Denied>()),
    );
    final expiry = DateTime.parse(plan['expiresUtc']);
    expect(
      () => check({'checkedUtc': expiry.toIso8601String()}, expiry),
      throwsA(isA<Denied>()),
    );
  });
  test('两档同题，计数保留所有影响输入的字段，禁止历史、工具、采样与截断', () {
    expect(plan['worstMicroUsd'], 307200);
    expect(
      plan['countUrl'],
      'https://api.openai.com/v1/responses/input_tokens',
    );
    expect(plan['generateUrl'], 'https://api.openai.com/v1/responses');
    final tasks = plan['tasks'];
    expect(tasks[0]['count']['input'], tasks[1]['count']['input']);
    for (final t in tasks) {
      final count = t['count'];
      expect(count.keys.toSet(), {
        'input',
        'reasoning',
        'truncation',
        'text',
        'model',
      });
      expect(t['generate'], {
        ...count,
        'store': false,
        'max_output_tokens': 4096,
        'service_tier': 'default',
      });
      expect(count['text']['format']['strict'], true);
      expect(count['truncation'], 'disabled');
      expect(count['input'][1]['content'], contains('信始终密封'));
    }
  });
  test('按 USD 分别计算读写缓存和输出，缺写入量取保守上界', () {
    expect(OpenAiWriter.sol.reserve(8192, 4096), 61440);
    expect(OpenAiWriter.astra.reserve(8192, 4096), 245760);
    expect(OpenAiWriter.sol.meter(bill(), 600, 4096)['microUsd'], 3110);
    expect(OpenAiWriter.astra.meter(bill(), 600, 4096)['microUsd'], 12440);
    final u = bill();
    u['input_tokens_details'].remove('cache_write_tokens');
    expect(OpenAiWriter.sol.meter(u, 600, 4096)['microUsd'], 3260);
  });
  test('北京时间高峰边界、节假日和周末，不猜测假期状态', () {
    String band(int h, {int day = 30, bool? holiday = false}) =>
        deepSeekTimeBand(DateTime.utc(2026, 12, day, h - 8), holiday: holiday);
    for (final h in [9, 11, 14, 17]) {
      expect(band(h), 'peak');
      expect(band(h, holiday: null), 'checkHoliday');
      expect(band(h, holiday: true), 'offPeak');
      expect(band(h, day: 27), 'offPeak');
    }
    for (final h in [8, 12, 13, 18, 23]) {
      expect(band(h), 'offPeak');
    }
  });
  test('无参只列计划，拒绝外部路径和无效授权', () async {
    final config = (await Isolate.packageConfig)!.toFilePath();
    for (final args in [
      <String>[],
      ['execute', 'extra'],
      ['execute'],
    ]) {
      final p = await Process.start(
        Platform.resolvedExecutable,
        [
          '--disable-dart-dev',
          '--packages=$config',
          'agent/tool/openai_l0.dart',
          ...args,
        ],
        environment: {'OPENAI_API_KEY': 'unused', 'DEEPSEEK_API_KEY': 'unused'},
      );
      final out = p.stdout.transform(utf8.decoder).join();
      final err = p.stderr.transform(utf8.decoder).join();
      p.stdin.writeln('{}');
      await p.stdin.close();
      expect(await p.exitCode, args.isEmpty ? 0 : 64);
      final body = await out;
      expect(body + await err, isNot(contains('unused')));
      if (args.isEmpty) {
        expect(jsonDecode(body)['digest'], digest(plan));
      } else {
        expect(body, isEmpty);
      }
    }
  }, timeout: const Timeout(Duration(minutes: 1)));

  group('仅本机回环', () {
    late Directory dir;
    late HttpServer server;
    late List<String> paths;
    late FutureOr<void> Function(HttpResponse, Json, int) respond;
    setUp(() async {
      dir = (Directory(
        '.local',
      )..createSync()).createTempSync('openai-test-').absolute;
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      paths = [];
      respond = (r, raw, i) => r.write(jsonEncode(raw));
      server.listen((req) async {
        final i = paths.length;
        paths.add(req.uri.path);
        final isCount = i.isEven;
        expect(
          req.uri.path,
          isCount ? '/v1/responses/input_tokens' : '/v1/responses',
        );
        expect(req.method, 'POST');
        expect(req.headers.value('authorization'), 'Bearer $secret');
        final body = jsonDecode(await utf8.decoder.bind(req).join());
        final task = plan['tasks'][i ~/ 2];
        expect(body, task[isCount ? 'count' : 'generate']);
        final pending = lab.inspectMock(dir);
        expect(pending['attempts'].last['state'], 'unknown');
        expect(pending['heldMicroUsd'], isCount ? 0 : task['reserveMicroUsd']);
        final raw = isCount
            ? <String, dynamic>{
                'object': 'response.input_tokens',
                'input_tokens': 600,
              }
            : generated(body['model']);
        try {
          req.response.headers.contentType = ContentType.json;
          await respond(req.response, raw, i);
          await req.response.close();
        } on IOException {
          // Test client has closed after timeout.
        }
      });
    });
    tearDown(() async {
      await server.close(force: true);
      for (final f in dir.listSync().whereType<File>()) {
        final content = f.readAsStringSync();
        for (final text in [secret, private, 'Bearer ', 'reasoning_content']) {
          expect(content, isNot(contains(text)));
        }
      }
    });
    Future<Json> run() => lab.rehearse(dir, server.port);
    test('两档各计数和生成一次，盲评输出只含题稿，重开不补发', () async {
      final r = await run();
      expect(r['complete'], true, reason: r.toString());
      expect(r['estimateMicroUsd'], 15550);
      expect(r['heldMicroUsd'], 0);
      expect(paths, hasLength(4));
      final blind = lab.blindPair(r);
      expect(blind.keys.toSet(), {'A', 'B'});
      expect(blind['A']['body'], isNot(blind['B']['body']));
      expect(jsonEncode(blind), isNot(contains('gpt')));
      expect(r, lab.inspectMock(dir));
      await expectLater(run(), throwsA(isA<Denied>()));
      expect(paths, hasLength(4));
    });
    test('并发认领不可重复使用同一授权', () async {
      Future<bool> start() async {
        try {
          return (await run())['complete'];
        } on Denied {
          return false;
        }
      }

      expect(
        await Future.wait([start(), start()]),
        unorderedEquals([true, false]),
      );
      expect(paths, hasLength(4));
    });
    for (final issue in [
      'countHigh',
      'countZero',
      'countFloat',
      'redirect',
      'rate',
      'missing',
      'mismatch',
      'wrongModel',
      'wrongTier',
      'over',
      'reasoning',
      'cache',
      'impossible',
      'overflow',
      'secret',
      'tool',
      'refusal',
      'invalid',
      'empty',
      'truncated',
      'stored',
      'duplicate',
      'secondError',
    ]) {
      test('异常 $issue 停止整批、保留费用和失败状态', () async {
        final count = issue.startsWith('count') || issue == 'redirect';
        final last = issue == 'duplicate' || issue == 'secondError';
        respond = (r, raw, i) {
          if (i ==
              (count
                  ? 0
                  : last
                  ? 3
                  : 1)) {
            switch (issue) {
              case 'countHigh':
                raw['input_tokens'] = 8193;
              case 'countZero':
                raw['input_tokens'] = 0;
              case 'countFloat':
                raw['input_tokens'] = 600.0;
              case 'redirect':
                r.statusCode = 307;
                r.headers.set(
                  'location',
                  'http://127.0.0.1:${server.port}/bad',
                );
              case 'rate':
                r.statusCode = 429;
              case 'missing':
                raw.remove('usage');
              case 'mismatch':
                raw['usage']['input_tokens'] = 700;
              case 'wrongModel':
                raw['model'] = 'deepseek-flash';
              case 'wrongTier':
                raw['service_tier'] = 'priority';
              case 'over':
                raw['usage']['output_tokens'] = 4097;
              case 'reasoning':
                raw['usage']['output_tokens_details']['reasoning_tokens'] = 201;
              case 'impossible':
                raw['usage']['output_tokens_details']['reasoning_tokens'] = 200;
              case 'overflow':
                raw['usage']['input_tokens_details']['cache_write_tokens'] =
                    9223372036854775807;
              case 'cache':
                raw['usage']['input_tokens_details']['cache_write_tokens'] =
                    501;
              case 'secret':
                raw['output'].last['content'].first['text'] = jsonEncode({
                  'title': secret,
                  'body': 'x',
                });
              case 'tool':
                raw['output'].add(<String, dynamic>{'type': 'web_search_call'});
              case 'refusal':
                raw['output'].last['content'].first['type'] = 'refusal';
              case 'invalid':
                raw['output'].last['content'].first['text'] = '{}';
              case 'empty':
                raw['output'] = [];
              case 'truncated':
                raw['status'] = 'incomplete';
              case 'stored':
                raw['store'] = true;
              case 'duplicate':
                raw['id'] = 'resp_1';
              case 'secondError':
                r.statusCode = 503;
            }
          }
          r.write(jsonEncode(raw));
        };
        final result = await run();
        expect(result['complete'], false);
        expect(
          paths,
          hasLength(
            count
                ? 1
                : last
                ? 4
                : 2,
          ),
        );
        expect(() => lab.blindPair(result), throwsA(isA<Denied>()));
        if (issue == 'mismatch') {
          expect(result['attempts'].last['reported']['input_tokens'], 700);
          expect(result['needsReconciliation'], true);
        }
        final known = [
          'impossible',
          'secret',
          'tool',
          'refusal',
          'invalid',
          'empty',
          'truncated',
          'stored',
        ].contains(issue);
        expect(
          result['heldMicroUsd'],
          count || known
              ? 0
              : last
              ? 245760
              : 61440,
        );
        expect(result, lab.inspectMock(dir));
      });
    }
    test('超时留下整笔预留，迟到不覆盖', () async {
      respond = (r, raw, i) async {
        if (i == 1) {
          await Future<void>.delayed(const Duration(milliseconds: 450));
        }
        r.write(jsonEncode(raw));
      };
      final r = await lab.rehearse(dir, server.port, timeoutMs: 200);
      expect(r['heldMicroUsd'], 61440);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(r, lab.inspectMock(dir));
      expect(paths, hasLength(2));
    });
    test('生成请求发出后强杀，复读保持占额', () async {
      final ready = Completer<void>();
      final release = Completer<void>();
      respond = (r, raw, i) async {
        if (i == 1) {
          ready.complete();
          await release.future;
        }
        r.write(jsonEncode(raw));
      };
      final config = (await Isolate.packageConfig)!.toFilePath();
      final p = await Process.start(Platform.resolvedExecutable, [
        '--disable-dart-dev',
        '--packages=$config',
        'agent/test/openai/worker.dart',
        dir.path,
        '${server.port}',
      ]);
      try {
        await ready.future.timeout(const Duration(seconds: 15));
      } finally {
        p.kill(ProcessSignal.sigkill);
        await p.exitCode;
        release.complete();
      }
      expect(lab.inspectMock(dir)['heldMicroUsd'], 61440);
      await expectLater(run(), throwsA(isA<Denied>()));
      expect(paths, hasLength(2));
    });
    test('篡改回执不再可信，拒绝重开', () async {
      await run();
      final f = dir.listSync().whereType<File>().singleWhere(
        (f) => f.path.endsWith('.json'),
      );
      f.writeAsStringSync(f.readAsStringSync().replaceAll('船到了', '已拆信'));
      expect(() => lab.inspectMock(dir), throwsA(isA<Denied>()));
      await expectLater(run(), throwsA(isA<Denied>()));
    });
  });
}
