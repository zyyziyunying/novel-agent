import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import '../../tool/l0.dart' as l0;

const secret = 'fixture-only-secret';
const private = 'HIDDEN_THOUGHT';
Json fixture({int input = 400, int output = 100, int thinking = 0}) => {
  'model': 'deepseek-flash',
  'id': 'example-$thinking',
  'object': 'chat.completion',
  'choices': [
    {
      'index': 0,
      'finish_reason': 'stop',
      'message': <String, dynamic>{
        'role': 'assistant',
        'content': jsonEncode({'title': '过河', 'body': '信未拆。'}),
        if (thinking > 0) 'reasoning_content': private,
      },
    },
  ],
  'usage': {
    'prompt_tokens': input,
    'completion_tokens': output,
    'total_tokens': input + output,
    'prompt_cache_hit_tokens': 61,
    'prompt_cache_miss_tokens': input - 61,
    'prompt_tokens_details': {'cached_tokens': 61},
    'completion_tokens_details': {'reasoning_tokens': thinking},
  },
};

void main() {
  late Directory temp;
  late HttpServer server;
  late Json plan;
  late String config;
  late List<List<int>> bodies;
  late FutureOr<void> Function(HttpResponse, int) serve;
  setUpAll(() async {
    config = (await Isolate.packageConfig)!.toFilePath();
    plan = await l0.l0Plan();
  });
  setUp(() async {
    final base = Directory('.local')..createSync();
    temp = base.createTempSync('l0-test-').absolute;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    bodies = [];
    serve = (r, i) => r.write(jsonEncode(fixture(thinking: i == 2 ? 10 : 0)));
    server.listen((req) async {
      expect(req.method, 'POST');
      expect(req.uri.toString(), '/chat/completions');
      expect(req.headers.value('authorization'), 'Bearer $secret');
      bodies.add(await req.fold<List<int>>([], (a, b) => a..addAll(b)));
      final response = req.response;
      response.headers.contentType = ContentType.json;
      try {
        await serve(response, bodies.length);
        await response.close();
      } on IOException {
        // Client may already have timed out or been killed.
      }
    });
  });
  tearDown(() async {
    await server.close(force: true);
    for (final file in temp.listSync().whereType<File>()) {
      final raw = file.readAsStringSync();
      expect(raw, isNot(contains(secret)));
      expect(raw, isNot(contains(private)));
      expect(raw, isNot(contains('reasoning_content')));
    }
  });
  Future<Json> run() => l0.rehearseL0(temp, server.port);
  Future<Process> worker() => Process.start(Platform.resolvedExecutable, [
    '--disable-dart-dev',
    '--packages=$config',
    'agent/test/l0/worker.dart',
    temp.path,
    '${server.port}',
  ]);
  test('审批与固定批次、工作区、阶段清单、费率复核和期限绑定', () {
    final now = DateTime.utc(2026, 12, 30);
    final permit = {
      'approve': l0.approvalId(plan),
      'priceVerified': true,
      'checkedUtc': now.toIso8601String(),
      'maxMicroCny': 2200000,
    };
    void check(Json diff, [DateTime? t]) =>
        l0.verifyApproval(plan, jsonEncode({...permit, ...diff}), t ?? now);
    check({});
    for (final change in <Json>[
      {'approve': digest(plan)},
      {'priceVerified': false},
      {'maxMicroCny': 1000000},
      {'maxMicroCny': 5000000},
      {'extra': 'other'},
      {'checkedUtc': '2026-12-31T00:00:00Z'},
    ]) {
      expect(() => check(change), throwsA(anything));
    }
    expect(
      () => check({}, now.add(const Duration(minutes: 10))),
      throwsA(isA<Denied>()),
    );
    final expires = DateTime.parse(plan['expiresUtc']);
    expect(
      () => check({'checkedUtc': expires.toIso8601String()}, expires),
      throwsA(isA<Denied>()),
    );
    expect(plan['serialMaxMicroCny'], 2179072);
    expect(plan['endpoint'], 'https://api.deepseek.com/chat/completions');
  });
  test('默认只打印清单，环境标记、额外端点及错误授权不进入派发', () async {
    for (final args in [
      <String>[],
      ['execute', 'http://127.0.0.1:${server.port}'],
      ['execute'],
    ]) {
      final p = await Process.start(
        Platform.resolvedExecutable,
        [
          '--disable-dart-dev',
          '--packages=$config',
          'agent/tool/l0.dart',
          ...args,
        ],
        environment: {'DEEPSEEK_API_KEY': secret, 'NOVEL_DATA_DIR': temp.path},
      );
      final out = p.stdout.transform(utf8.decoder).join();
      final err = p.stderr.transform(utf8.decoder).join();
      p.stdin.writeln('{}');
      await p.stdin.close();
      expect(await p.exitCode, args.isEmpty ? 0 : 64);
      final body = await out;
      expect(body + await err, isNot(contains(secret)));
      if (args.isEmpty) {
        expect(jsonDecode(body)['digest'], digest(plan));
      } else {
        expect(body, isEmpty);
      }
    }
    expect(bodies, isEmpty);
    expect(temp.listSync(), isEmpty);
  }, timeout: const Timeout(Duration(minutes: 1)));
  test('真实回环 HTTP 各一次，边界预留可见，逐字节匹配，复读不派发', () async {
    serve = (r, i) {
      final pending = l0.inspectRehearsal(temp);
      expect(pending['heldMicroCny'], 2129920);
      expect(pending['spentCeilingMicroCny'], i == 1 ? 0 : 49152);
      r.write(
        jsonEncode(
          i == 1 ? fixture(input: 8192, output: 4096) : fixture(thinking: 10),
        ),
      );
    };
    final report = await run();
    expect(report['complete'], true, reason: report.toString());
    expect(bodies, hasLength(2));
    for (final (i, bytes) in bodies.indexed) {
      final call = plan['calls'][i];
      expect(sha256.convert(bytes).toString(), call['sha256']);
      expect(jsonDecode(utf8.decode(bytes)), call['body']);
    }
    expect(report['heldMicroCny'], 0);
    expect(report['spentCeilingMicroCny'], 50752);
    expect(report, l0.inspectRehearsal(temp));
    await expectLater(run(), throwsA(isA<Denied>()));
    expect(bodies, hasLength(2));
  });
  for (final code in [301, 302, 307, 308, 401, 429, 500, 503]) {
    test('HTTP $code 无跟随或重试，整批停发', () async {
      serve = (r, i) {
        r.statusCode = code;
        r.headers.set(
          'location',
          'http://127.0.0.1:${server.port}/chat/completions',
        );
        r.write(secret);
      };
      final report = await run();
      expect(bodies, hasLength(1));
      expect(report['attempts'].single['http'], code);
      expect(report['heldMicroCny'], 2129920);
      expect(report['complete'], false);
    });
  }
  for (final reason in [
    'model',
    'counts',
    'missing',
    'cache',
    'overflow',
    'input',
    'invalid',
    'length',
    'empty',
    'secret',
    'oversize',
    'malformed',
  ]) {
    test('$reason 首次失败即停止，保留可核账用量', () async {
      serve = (r, i) {
        final f = fixture();
        final c = f['choices'].first;
        switch (reason) {
          case 'model':
            f['model'] = 'unapproved';
          case 'counts':
            f['usage']['total_tokens'] = 1;
          case 'missing':
            f.remove('usage');
          case 'cache':
            f['usage']['prompt_cache_hit_tokens'] = 60;
          case 'overflow':
            f['usage'] = fixture(output: 4097)['usage'];
          case 'input':
            f['usage'] = fixture(input: 8193)['usage'];
          case 'invalid':
            c['message']['content'] = '{"draft":1}';
          case 'length':
            c['finish_reason'] = 'length';
          case 'empty':
            c['message']['content'] = '{"title":"a","body":" "}';
          case 'secret':
            c['message']['content'] = jsonEncode({
              'title': secret,
              'body': 'x',
            });
          case 'oversize':
            r.write('x' * 1048577);
            return;
          case 'malformed':
            r.write('[]');
            return;
        }
        r.write(jsonEncode(f));
      };
      final report = await run();
      expect(report['complete'], false);
      expect(bodies, hasLength(1));
      expect(report['attempts'].single['draft'], null);
      final known = [
        'input',
        'invalid',
        'length',
        'empty',
        'secret',
      ].contains(reason);
      expect(report['heldMicroCny'], known ? 0 : 2129920);
    });
  }
  test('第二笔失联，已结算加保留额不超过上限', () async {
    serve = (r, i) async {
      if (i == 1) {
        r.write(jsonEncode(fixture(input: 8192, output: 4096)));
      } else {
        final s = await r.detachSocket(writeHeaders: false);
        s.destroy();
      }
    };
    final report = await run();
    expect(report['spentCeilingMicroCny'] + report['heldMicroCny'], 2179072);
    expect(report['complete'], false);
    expect(bodies, hasLength(2));
  });
  for (final batch in [true, false]) {
    test('超时后迟到不能释放预留 batch=$batch', () async {
      serve = (r, i) async {
        await Future<void>.delayed(const Duration(milliseconds: 450));
        r.write(jsonEncode(fixture()));
      };
      final report = await l0.rehearseL0(
        temp,
        server.port,
        callMs: batch ? 90000 : 200,
        batchMs: batch ? 200 : 180000,
      );
      expect(report['attempts'].single['state'], 'timeout');
      expect(report['heldMicroCny'], 2129920);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(l0.inspectRehearsal(temp), report);
      expect(bodies, hasLength(1));
    });
  }
  test('两个独立进程共用一次许可，只有一组请求', () async {
    final workers = await Future.wait([worker(), worker()]);
    final codes = await Future.wait(workers.map((w) => w.exitCode));
    expect(codes, unorderedEquals([0, 64]));
    expect(bodies, hasLength(2));
    expect(l0.inspectRehearsal(temp)['complete'], true);
  });
  test('已收到首个请求后强杀，跨进程禁止重开，保留整笔', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    serve = (r, i) {
      entered.complete();
      return release.future;
    };
    final w = await worker();
    await entered.future.timeout(const Duration(seconds: 15));
    w.kill(ProcessSignal.sigkill);
    await w.exitCode;
    release.complete();
    final report = l0.inspectRehearsal(temp);
    expect(report['heldMicroCny'], 2129920);
    expect(report['complete'], false);
    await expectLater(run(), throwsA(isA<Denied>()));
    expect(bodies, hasLength(1));
  });
  test('拒绝重复回执标识且保留第二笔未知预留', () async {
    serve = (r, i) {
      final f = fixture(thinking: i == 2 ? 10 : 0);
      f['id'] = 'duplicate';
      r.write(jsonEncode(f));
    };
    final result = await run();
    expect(result['complete'], false);
    expect(result['heldMicroCny'], 2129920);
    expect(result['attempts'].last['state'], 'duplicate');
  });
  test('已认领进程才读取一次凭证', () async {
    var reads = 0;
    Future<Json> launch() => l0.rehearseL0(
      temp,
      server.port,
      onCredential: () {
        reads++;
      },
    );
    await launch();
    await expectLater(launch(), throwsA(isA<Denied>()));
    expect(reads, 1);
  });
  for (final reason in [
    'offPositive',
    'offContent',
    'highMissing',
    'highZero',
    'serverTool',
    'error',
    'safety',
    'legacyCall',
    'missingId',
  ]) {
    test('异常回执 $reason 停批', () async {
      final high = reason.startsWith('high');
      serve = (r, i) {
        final f = fixture();
        f['id'] = 'response-$i';
        if (!high || i == 2) {
          final u = f['usage'];
          switch (reason) {
            case 'offContent':
              f['choices'].first['message']['reasoning_content'] = private;
            case 'offPositive':
              u['completion_tokens_details']['reasoning_tokens'] = 2;
            case 'highMissing':
              u.remove('completion_tokens_details');
            case 'highZero':
              break;
            case 'serverTool':
              u['server_tool_use'] = {'tool_search': 1};
            case 'safety':
              u['completion_tokens_details']['safety_tokens'] = 101;
            case 'error':
              f['error'] = {'message': secret};
            case 'legacyCall':
              f['choices'].first['message']['function_call'] = {};
            case 'missingId':
              f.remove('id');
          }
        }
        r.write(jsonEncode(f));
      };
      final result = await run();
      expect(result['complete'], false);
      expect(bodies, hasLength(high ? 2 : 1));
      if (high || reason.startsWith('off')) {
        expect(result['attempts'].last['state'], 'thinking');
      }
      expect(result['attempts'].last['evidence']['usage']['total_tokens'], 500);
    });
  }
  test('回执尚未原子发布时按未知保留且不重发', () async {
    await run();
    final f = temp.listSync().whereType<File>().singleWhere(
      (f) => f.path.endsWith('.end1.json'),
    );
    f.renameSync('${f.path}.part').writeAsStringSync('{');
    final r = l0.inspectRehearsal(temp);
    expect(r['attempts'].last['state'], 'unknown');
    expect(r['heldMicroCny'], 2129920);
    expect(r['complete'], false);
    await expectLater(run(), throwsA(isA<Denied>()));
    expect(bodies, hasLength(2));
  });
  test('账本被修改时拒绝复核，不重发', () async {
    await run();
    final f = temp.listSync().whereType<File>().singleWhere(
      (f) => f.path.endsWith('.end0.json'),
    );
    f.writeAsStringSync(f.readAsStringSync().replaceAll('信未拆', '信已拆'));
    expect(() => l0.inspectRehearsal(temp), throwsA(isA<Denied>()));
    await expectLater(run(), throwsA(isA<Denied>()));
    expect(bodies, hasLength(2));
  });
}
