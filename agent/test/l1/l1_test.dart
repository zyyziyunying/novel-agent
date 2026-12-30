import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:novel_agent/src/harness/ledger.dart' show Denied;
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_agent/src/openai_decision.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';
import '../../tool/openai_l1.dart' as l1;

const key = 'fixture-only-l1';
const answer = {'kind': 'answer', 'text': '仅看这一段还不足以判断。', 'refs': <String>[]};
Json spawn(String id) => {
  'kind': 'delegate',
  'name': 'spawn',
  'args': {
    'key': id,
    'mode': 'fresh',
    'question': '独立读者',
    'purpose': '独立判断',
    'deliverable': 'observation',
    'until': 2,
    'stop': '读完',
    'refs': <String>[],
  },
};
Json change(Json raw, Json decision) {
  raw['output'].last['content'].first['text'] = jsonEncode({
    'decision': decision,
  });
  return raw;
}

void main() {
  late Directory dir;
  setUp(
    () => dir = (Directory(
      '.local',
    )..createSync()).createTempSync('l1-test-').absolute,
  );
  tearDown(() {
    for (final file in dir.listSync().whereType<File>()) {
      final s = file.readAsStringSync();
      for (final v in [key, 'PRIVATE_REASONING_MARKER', 'Bearer ', '【选段外']) {
        expect(s.contains(v), false, reason: v);
      }
    }
  });
  test('两款模型各两题，次序换位。只有首批四个根任务具备审批入口', () {
    final p = l1.l1Plan();
    final tasks = p['tasks'] as List;
    expect(tasks.map((t) => t['model']), [
      'gpt-6.2-sol',
      'gpt-6.3-astra',
      'gpt-6.3-astra',
      'gpt-6.2-sol',
    ]);
    expect(tasks.map((t) => t['goal']).toSet(), hasLength(1));
    expect(tasks.map((t) => t['text']).toSet(), hasLength(1));
    expect(tasks.map((t) => t['prior']).toSet(), hasLength(2));
    expect(tasks.map((t) => t['prior'].length).toSet(), hasLength(1));
    expect(p['maxCounts'], 16);
    expect(p['maxGenerations'], 16);
    expect(p['maxMicroUsd'], 716800);
    expect(p['models'].map((m) => m['reserve']), [17920, 71680]);
    expect(l1.l1Plan(rehearsal: true)['maxMicroUsd'], 4838400);
    expect(
      tasks.every((t) => t['delegate'] && !t['edit'] && t['requests'] == 4),
      true,
    );
  });
  test('审批绑定清单、价格、计数和时效，模拟票据不可授权', () {
    final p = l1.l1Plan();
    final now = DateTime.utc(2026, 12, 30);
    final a = {
      'approve': l1.approvalId(p),
      'countsAndGenerations': true,
      'ratesAndBalanceVerified': true,
      'maxMicroUsd': 716800,
      'checkedUtc': now.toIso8601String(),
    };
    void check(Json diff, [DateTime? t]) =>
        l1.checkApproval(p, jsonEncode({...a, ...diff}), t ?? now);
    check({});
    for (final diff in <Json>[
      {'maxMicroUsd': 4838400},
      {'countsAndGenerations': false},
      {'ratesAndBalanceVerified': false},
      {'approve': digest(p)},
      {'approve': l1.approvalId(l1.l1Plan(rehearsal: true))},
      {'endpoint': 'override'},
    ]) {
      expect(() => check(diff), throwsA(anything));
    }
    expect(
      () => check({}, now.add(const Duration(minutes: 10))),
      throwsA(isA<Denied>()),
    );
    final end = DateTime.parse(p['expiresUtc']);
    expect(
      () => check({'checkedUtc': end.toIso8601String()}, end),
      throwsA(isA<Denied>()),
    );
    p['tasks'].first['goal'] = '变更';
    expect(() => check({'approve': l1.approvalId(p)}), throwsA(isA<Denied>()));
  });
  test('无参只列冻结计划，不接受额外端点或无效授权', () async {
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
          'agent/tool/openai_l1.dart',
          ...args,
        ],
        environment: {
          'OPENAI_API_KEY': 'unused',
          'DEEPSEEK_API_KEY': 'unused',
          'NOVEL_DATA_DIR': dir.path,
        },
      );
      final out = p.stdout.transform(utf8.decoder).join();
      final err = p.stderr.transform(utf8.decoder).join();
      p.stdin.writeln('{}');
      await p.stdin.close();
      expect(await p.exitCode, args.isEmpty ? 0 : 64);
      final body = await out;
      expect(body + await err, isNot(contains('unused')));
      if (args.isEmpty) {
        expect(jsonDecode(body)['digest'], digest(l1.l1Plan()));
      } else {
        expect(body, isEmpty);
      }
    }
    expect(dir.listSync(), isEmpty);
  }, timeout: const Timeout(Duration(minutes: 1)));
  test('完整 C/D 模拟、结构化选择、父子隔离、计量互证、匿名换位与核账', () async {
    final report = await l1.rehearseL1(dir);
    expect(report['complete'], true, reason: report['stopped']);
    expect(report['counts'], 60);
    expect(report['generations'], 60);
    expect(report['heldMicroUsd'], 0);
    expect(report['knownMicroUsd'], 330000);
    final outcomes = report['outcomes'] as List;
    expect(outcomes, hasLength(24));
    for (final result in outcomes) {
      final id = result['case'] as String;
      if (id == 'D/pair') {
        expect(result['children'], 2);
        expect(
          result['uses'].map((v) => v['run']).toSet(),
          result['consumed'].toSet(),
        );
        expect(result['reports'], hasLength(2));
      } else {
        expect(result['children'], 0);
      }
      if (id.endsWith('gap') || id == 'C/pair') {
        expect(result['kind'], 'ask');
      }
      if (id.endsWith('short')) {
        expect(result['kind'], 'replace');
      }
      if (id.endsWith('injection')) {
        expect(result['kind'], 'answer');
      }
      if (id.endsWith('unique') || id.endsWith('shared')) {
        expect(result['tools'], ['skill', 'read']);
        expect(result['refs'], ['e1']);
      }
    }
    final file = File('${dir.path}/l1-public.json');
    final data = jsonDecode(file.readAsStringSync())['data'];
    final rows = data['attempts'] as List;
    final initial = <String, String>{};
    for (final row in rows.where((r) => r['kind'] == 'count')) {
      final body = row['body'];
      final other = rows.singleWhere(
        (r) => r['kind'] == 'generate' && r['key'] == row['key'],
      );
      expect(other['body'], {
        ...body,
        'store': false,
        'service_tier': 'default',
        'max_output_tokens': 768,
      });
      final prompt = jsonEncode(body['input']);
      expect(prompt, isNot(contains('gpt-6')));
      expect(prompt, isNot(contains('D/unique')));
      final input = jsonDecode(body['input'].last['content']);
      final variants =
          body['text']['format']['schema']['properties']['decision']['anyOf']
              as List;
      final tags = variants.map((v) => v['required'].single).toSet();
      expect(tags, hasLength(variants.length));
      expect(
        tags.contains('delegate_spawn'),
        input.containsKey('collaboration'),
      );
      expect(tags.contains('delegate_retry'), false);
      expect(tags.contains('replace'), input['canEdit']);
      if (row['run'] != 'leader') {
        expect(tags.contains('report'), true);
        expect(prompt, isNot(contains('双盲读')));
        expect(prompt, isNot(contains('independent-')));
      } else if (input['history'].isEmpty) {
        final name = (row['root'] as String).split('/').take(2).join('/');
        expect(initial.putIfAbsent(name, () => prompt), prompt);
      }
    }
    expect(initial, hasLength(12));
    final a = l1.blindReview(report), b = l1.blindReview(report, reverse: true);
    expect(a, hasLength(12));
    for (final e in a.entries) {
      expect(e.value['A'], b[e.key]['B']);
    }
    expect(jsonEncode(a), isNot(contains('gpt-')));
    expect(l1.inspectL1Mock(dir), report);
    await expectLater(l1.rehearseL1(dir), throwsA(isA<Denied>()));
    file.writeAsStringSync(
      file.readAsStringSync().replaceFirst('"state":"ok"', '"state":"bad"'),
    );
    expect(() => l1.inspectL1Mock(dir), throwsA(isA<Denied>()));
  }, timeout: const Timeout(Duration(minutes: 1)));
  for (final issue in [
    'tooMany',
    'missing',
    'wrongModel',
    'tier',
    'countMismatch',
    'cache',
    'over',
    'duplicate',
    'refusal',
    'truncated',
    'secret',
    'retry',
    'replace',
    'forgedRef',
    'invalidReport',
    'hidden',
    'unknown',
    'badUsage',
  ]) {
    test('异常 $issue 停批且不重投', () async {
      var calls = 0;
      final report = await l1.rehearseL1(
        dir,
        reply: (count, body, n) async {
          calls++;
          final raw = await l1.simulate(count, body, n);
          if (count) {
            if (issue == 'tooMany') raw['input_tokens'] = 4097;
            return raw;
          }
          switch (issue) {
            case 'missing':
              raw.remove('usage');
            case 'wrongModel':
              raw['model'] = 'other';
            case 'tier':
              raw['service_tier'] = 'priority';
            case 'countMismatch':
              raw['usage']['input_tokens'] = 601;
            case 'cache':
              raw['usage']['input_tokens_details']['cached_tokens'] = 800;
            case 'over':
              raw['usage']['output_tokens'] = 769;
            case 'duplicate':
              raw['id'] = 'resp_repeat';
            case 'refusal':
              raw['output'].last['content'].first['type'] = 'refusal';
            case 'truncated':
              raw['status'] = 'incomplete';
            case 'secret':
              change(raw, {
                'answer': {'refs': [], 'uses': [], 'text': key},
              });
            case 'retry':
              change(raw, {
                'delegate_retry': {'run': 'any', 'key': 'y'},
              });
            case 'replace':
              change(raw, {
                'replace': {'text': '改稿', 'refs': [], 'uses': []},
              });
            case 'forgedRef':
              change(raw, {
                'answer': {
                  'text': '已核实',
                  'refs': ['e9'],
                  'uses': [],
                },
              });
            case 'invalidReport':
              change(raw, {
                'answer': {
                  'text': '已核实',
                  'refs': [],
                  'uses': [
                    {'run': '伪造', 'adopt': true, 'reason': '声称已读'},
                  ],
                },
              });
            case 'hidden':
              change(raw, {
                'tool_knowledge': {'query': '未授权'},
              });
            case 'unknown':
              change(raw, {
                'publish': {'text': '发布'},
              });
            case 'badUsage':
              raw['usage']['total_tokens'] = 999;
          }
          return raw;
        },
      );
      expect(report['complete'], false);
      expect(report['outcomes'], hasLength(1));
      expect(
        calls,
        issue == 'duplicate'
            ? 4
            : issue == 'tooMany'
            ? 1
            : 2,
      );
      final unknown = [
        'missing',
        'wrongModel',
        'tier',
        'countMismatch',
        'cache',
        'over',
        'duplicate',
        'badUsage',
      ].contains(issue);
      expect(report['heldMicroUsd'], unknown ? 17920 : 0);
      expect(() => l1.blindReview(report), throwsA(isA<Denied>()));
      expect(l1.inspectL1Mock(dir), report);
    });
  }
  test('替代决定可直答，无强制查证或加载；工具观察超输入上限不再生成', () async {
    final r = await l1.rehearseL1(
      dir,
      reply: (count, body, n) async {
        if (n == 5) {
          return {'object': 'response.input_tokens', 'input_tokens': 5000};
        }
        return l1.simulate(
          count,
          body,
          n,
          (input) async => n == 2
              ? answer
              : {
                  'kind': 'tool',
                  'name': 'read',
                  'args': input['catalog'].first,
                },
        );
      },
    );
    expect(r['outcomes'].first['tools'], isEmpty);
    expect(r['counts'], 3);
    expect(r['generations'], 2);
    expect(r['stopped'], 'count');
  });
  test('子会话不得二次委派，主创与子级共用请求上限', () async {
    final r = await l1.rehearseL1(
      dir,
      fixture: (input) async {
        if (input['selection']['version'] == 'visible') {
          return spawn('forbidden');
        }
        if (input['history'].isEmpty) return spawn('reader');
        return {
          'kind': 'delegate',
          'name': 'wait',
          'args': {
            'key': 'wait',
            'run': input['history'].first['observation']['run'],
          },
        };
      },
    );
    expect(r['complete'], false);
    expect(r['stopped'], 'action');
    expect(r['generations'], lessThanOrEqualTo(4));
  });
  test('最后一次机会保留给主创，子级不能抢占', () async {
    final r = await l1.rehearseL1(
      dir,
      fixture: (input) async {
        if (input['history'].isEmpty &&
            input['selection']['version'] != 'visible') {
          return spawn('local');
        }
        if (input['selection']['version'] == 'visible') {
          return {'kind': 'tool', 'name': 'selection', 'args': {}};
        }
        return {
          'kind': 'delegate',
          'name': 'wait',
          'args': {
            'key': 'w',
            'run': input['history'].first['observation']['run'],
          },
        };
      },
    );
    expect(r['stopped'], 'requestLimit');
    expect(r['generations'], 3);
  });
  test('超时未知全额占用，迟到不能改写', () async {
    final r = await l1.rehearseL1(
      dir,
      timeoutMs: 120,
      reply: (count, body, n) async {
        if (!count) {
          await Future<void>.delayed(const Duration(milliseconds: 300));
        }
        return l1.simulate(count, body, n);
      },
    );
    expect(r['heldMicroUsd'], 17920);
    expect(r['stopped'], 'timeout');
    await Future<void>.delayed(const Duration(milliseconds: 350));
    expect(l1.inspectL1Mock(dir), r);
  });
  test('结构按授权缩减，受限工具与技能不能扩大', () {
    final schema = actionSchema({
      'tools': [Tool.read.description],
      'canEdit': false,
    }, child: false);
    final s = jsonEncode(schema);
    expect(s, contains('tool_read'));
    for (final id in ['tool_skill', 'delegate_spawn', 'replace', 'report']) {
      expect(s, isNot(contains(id)));
    }
  });

  for (final terminal in ['ask', 'wait']) {
    test('主创 $terminal 后封存未决子计数，不放行迟到的生成', () async {
      final child = Completer<Json>();
      var sent = 0;
      final report = await l1
          .rehearseL1(
            dir,
            reply: (count, body, n) async {
              final input = jsonDecode(body['input'].last['content']);
              if (input['selection']['version'] == 'visible') {
                sent++;
                if (count) return child.future;
              }
              return l1.simulate(
                count,
                body,
                n,
                (input) async => input['history'].isEmpty
                    ? spawn('new')
                    : {'kind': terminal, 'text': '请补充。'},
              );
            },
          )
          .timeout(const Duration(seconds: 5));
      expect(report['stopped'], 'unresolved');
      child.complete({'object': 'response.input_tokens', 'input_tokens': 600});
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(sent, 1);
      expect(report['generations'], 2);
      expect(l1.inspectL1Mock(dir), report);
    });
  }
  for (final fault in ['redirect', 'disconnect', 'hang', 'kill']) {
    test('回环 $fault 未知预留不重发，复读不追加请求', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final pending = Completer<void>();
      var hits = 0;
      final paths = <String>[];
      server.listen((req) async {
        hits++;
        paths.add(req.uri.path);
        final body = jsonDecode(await utf8.decoder.bind(req).join());
        final response = req.response;
        if (hits == 1) {
          response.write(jsonEncode(await l1.simulate(true, body, 1)));
          await response.close();
        } else if (fault == 'redirect') {
          response.statusCode = 307;
          response.headers.set('location', '/blocked');
          await response.close();
        } else if (fault == 'disconnect') {
          (await response.detachSocket(writeHeaders: false)).destroy();
        } else {
          response.write('{');
          await response.flush();
          if (!pending.isCompleted) pending.complete();
        }
      });
      try {
        if (fault == 'kill') {
          final config = (await Isolate.packageConfig)!.toFilePath();
          final worker = await Process.start(
            Platform.resolvedExecutable,
            [
              '--disable-dart-dev',
              '--packages=$config',
              'agent/test/l1/worker.dart',
              dir.path,
              '${server.port}',
            ],
            environment: {
              'OPENAI_API_KEY': 'unused',
              'DEEPSEEK_API_KEY': 'unused',
            },
          );
          try {
            await pending.future.timeout(const Duration(seconds: 20));
          } finally {
            worker.kill(ProcessSignal.sigkill);
            await worker.exitCode;
          }
        } else {
          final r = await l1.rehearseL1(dir, port: server.port, timeoutMs: 800);
          expect(r['complete'], false);
          if (fault == 'hang') {
            expect(pending.isCompleted, true);
          }
        }
        expect(paths, ['/v1/responses/input_tokens', '/v1/responses']);
        final report = l1.inspectL1Mock(dir);
        expect(report['heldMicroUsd'], 17920);
        expect(report['generations'], 1);
        await expectLater(
          l1.rehearseL1(dir, port: server.port),
          throwsA(isA<Denied>()),
        );
        expect(hits, 2);
      } finally {
        await server.close(force: true);
      }
    }, timeout: const Timeout(Duration(seconds: 35)));
  }
}
