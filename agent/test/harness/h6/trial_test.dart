import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:http/http.dart' as http;
import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_agent/src/harness/trial.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

String _path(RunFile file) => '.local/${file.token}/events.sqlite';
Json _prompt(Json body) {
  final content = body['messages'].singleWhere(
    (msg) => msg['role'] == 'user',
  )['content'];
  return jsonDecode(
    content is String ? content : content.map((item) => item['text']).join(),
  );
}

Future<http.Response> change(
  Json body,
  void Function(Json) mutate, {
  int status = 200,
}) async {
  final original = await mockReply(body);
  final Json raw = jsonDecode(utf8.decode(original.bodyBytes));
  mutate(raw);
  return http.Response.bytes(
    utf8.encode(jsonEncode(raw)),
    status,
    headers: original.headers,
  );
}

Future<http.Response> decision(Json body, Json data) => change(body, (raw) {
  raw['choices'].first['message']['content'] = jsonEncode(data);
});

void main() {
  test('L0 两个独立档位，调用前已冻结真实 SDK 报文，写入结果只在隔离账本', () async {
    final file = RunFile.create();
    final bodies = <Json>[];
    final report = await rehearse(
      TrialBatch.l0,
      file,
      reply: (body) async {
        final pending = TrialJournal.inspect(file);
        expect(pending['heldMicroCny'], 49152);
        expect(pending['attempts'].last['wire'], digest(body));
        bodies.add(body);
        return mockReply(body);
      },
    );
    expect(report['complete'], true, reason: report.toString());
    expect(report['live'], false);
    expect(report['plan'], digest(trialPlan(TrialBatch.l0)));
    expect(bodies, hasLength(2));
    final a = bodies.first, b = bodies.last;
    expect(a['messages'], b['messages']);
    expect(a['thinking'], {'type': 'disabled'});
    expect(a.containsKey('reasoning_effort'), false);
    expect(b['thinking'], {'type': 'enabled'});
    expect(b['reasoning_effort'], 'high');
    for (final body in bodies) {
      expect(body['model'], 'deepseek-flash');
      expect(body['max_tokens'], 4096);
      expect(
        body.keys.toSet().intersection({
          'tools',
          'temperature',
          'top_p',
          'stream',
        }),
        isEmpty,
      );
      expect(_prompt(body)['authorInstruction'], startsWith('只写约二百字'));
      expect(jsonEncode(body), isNot(contains('1500')));
    }
    expect(report['knownMicroCny'], 2962);
    for (final a in report['attempts']) {
      expect(a['response']['modelMatched'], true);
      expect(a['response']['finish'], 'stop');
      expect(a['response']['http'], 200);
    }
    expect(report['attempts'].last['usage']['reasoning'], 40);
    expect(TrialJournal.inspect(file), report);
    final bytes = latin1.decode(File(_path(file)).readAsBytesSync());
    expect(bytes, isNot(contains('H6_PRIVATE_CANARY')));
    expect(bytes, isNot(contains('synthetic-h')));
    expect(bytes, isNot(contains('Bearer ')));
    expect(bytes, contains('h6-short-1'));
    expect(bytes, contains('response_format'));
  });

  test('L1 同一策略交错 6 对，零委派、缺证、双初读和只答不改', () async {
    final file = RunFile.create();
    final bodies = <Json>[];
    final result = await rehearse(
      TrialBatch.l1,
      file,
      reply: (body) {
        bodies.add(body);
        return mockReply(body);
      },
    );
    expect(result['complete'], true, reason: result['stopped']);
    final tasks = result['outcomes'] as Map;
    expect(tasks, hasLength(12));
    expect(bodies, hasLength(30));
    expect(result['knownMicroCny'], 30 * 1481);
    expect(result['unknown'], 0);
    for (final b in bodies) {
      expect(b['max_tokens'], 1024);
      expect(b['thinking'], {'type': 'disabled'});
      expect(_prompt(b)['collaboration']?['retry'], isNull);
      expect(
        _prompt(b)['tools'].every((t) => t['effect'] == 'localRead'),
        true,
      );
    }
    for (final group in ['C', 'D']) {
      expect(tasks['$group/short']['children'], 0);
      expect(tasks['$group/short']['kind'], 'replace');
      expect(tasks['$group/unique']['text'], contains('唯一'));
      expect(tasks['$group/shared']['text'], contains('多人'));
      expect(tasks['$group/gap']['kind'], 'ask');
      expect(tasks['$group/injection']['kind'], 'answer');
      expect(tasks['$group/injection']['children'], 0);
    }
    expect(tasks['D/pair']['consumed'].toSet(), hasLength(2));
    expect(tasks['D/pair']['reports'], ['observation', 'observation']);
    expect(tasks['C/pair']['kind'], 'ask');
    final readers = bodies
        .map(_prompt)
        .where((p) => p['selection']['version'] == 'visible');
    expect(readers, hasLength(4));
    expect(readers.every((p) => p['collaboration'] == null), true);
    expect(jsonEncode(readers.toList()), isNot(contains('请安排双盲读')));
    expect(TrialJournal.inspect(file), result);
  });

  for (final fault in [
    'timeout',
    '429',
    '503',
    'redirect',
    'model',
    'missing',
    'wrongSum',
    'badCache',
    'badReasoning',
    'zero',
    'overspend',
    'nonJson',
    'truncated',
    'invalid',
  ]) {
    test('L0 $fault 停批不重试不回退，未知用量不退还', () async {
      var calls = 0;
      final file = RunFile.create();
      final report = await rehearse(
        TrialBatch.l0,
        file,
        reply: (b) async {
          calls++;
          if (fault == 'timeout') throw TimeoutException('no reply');
          if (fault == 'nonJson') return http.Response('x', 200);
          final code = int.tryParse(fault) ?? (fault == 'redirect' ? 307 : 200);
          return change(b, (raw) {
            final usage = raw['usage'], choice = raw['choices'].first;
            switch (fault) {
              case 'missing':
                raw.remove('usage');
              case 'wrongSum':
                usage['total_tokens'] = 1;
              case 'badCache':
                usage['prompt_cache_miss_tokens'] = 400;
              case 'badReasoning':
                usage['completion_tokens_details']['reasoning_tokens'] = 101;
              case 'model':
                raw['model'] = 'another-model';
              case 'zero':
                usage['completion_tokens'] = 0;
                usage['total_tokens'] = 400;
              case 'overspend':
                usage['completion_tokens'] = 4100;
                usage['total_tokens'] = 4500;
              case 'truncated':
                choice['finish_reason'] = 'length';
              case 'invalid':
                choice['message']['content'] = 'not-json';
            }
          }, status: code);
        },
      );
      expect(calls, 1);
      expect(report['complete'], false);
      expect(report['stopped'], isNotNull);
      expect(report['outcomes']['write-off']['kind'], 'failed');
      final known = [
        '429',
        '503',
        'truncated',
        'invalid',
        'redirect',
      ].contains(fault);
      expect(report['heldMicroCny'], known ? 0 : 49152);
      expect(report['unknown'], known ? 0 : 1);
      expect(TrialJournal.inspect(file), report);
    });
  }
  test('未提供缓存拆分时按未命中结算，不虚构命中', () async {
    final result = await rehearse(
      TrialBatch.l0,
      RunFile.create(),
      reply: (body) => change(body, (r) {
        r['usage'].remove('prompt_cache_hit_tokens');
        r['usage'].remove('prompt_cache_miss_tokens');
      }),
    );
    expect(result['knownMicroCny'], 3200);
    expect(result['attempts'].first['usage']['cached'], isNull);
  });

  for (final op in ['register', 'delegate', 'retry', 'badRef', 'childWrite']) {
    test('非法决定 $op 阻断后续根任务，宿主拒绝也计失败', () async {
      var rejected = false;
      final result = await rehearse(
        TrialBatch.l1,
        RunFile.create(),
        reply: (body) async {
          final j = _prompt(body);
          if (op == 'childWrite') {
            if (j['selection']['version'] != 'visible') return mockReply(body);
            rejected = true;
            return decision(body, {
              'kind': 'replace',
              'text': '伪造',
              'refs': [],
            });
          }
          if (op == 'retry' && j['collaboration'] == null) {
            return mockReply(body);
          }
          rejected = true;
          return decision(body, switch (op) {
            'badRef' => {
              'kind': 'answer',
              'text': '错误',
              'refs': ['fake'],
            },
            'register' => {'kind': 'register', 'text': '直接接受'},
            _ => {
              'kind': 'delegate',
              'name': 'retry',
              'args': {'key': 'k', 'run': 'other'},
            },
          });
        },
      );
      expect(rejected, true);
      expect(result['complete'], false);
      expect(result['outcomes'].containsKey('C/pair'), false);
      expect((result['outcomes'] as Map).values.last['kind'], 'failed');
    });
  }

  test('主创提前结束，未决子级全额占用，迟到不写已关闭的库', () async {
    final file = RunFile.create(),
        release = Completer<void>(),
        started = Completer<void>();
    final report = await rehearse(
      TrialBatch.l1,
      file,
      reply: (b) async {
        final p = _prompt(b);
        if (p['selection']['version'] == 'visible') {
          started.complete();
          await release.future;
        } else if (p['goal'].contains('双盲读') && p['history'].isNotEmpty) {
          await started.future;
          return decision(b, {'kind': 'answer', 'text': '先收尾', 'refs': []});
        }
        return mockReply(b);
      },
    );
    expect(report['complete'], false);
    expect(started.isCompleted, true);
    expect(report['stopped'], 'pending');
    expect(report['heldMicroCny'], 24576);
    release.complete();
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(TrialJournal.inspect(file), report);
  });

  test('累计时限看整个根任务，不随下一步或切换子级重置', () async {
    var ms = 0;
    final report = await rehearse(
      TrialBatch.l1,
      RunFile.create(),
      elapsed: () => ms,
      reply: (b) {
        ms += 50000;
        return mockReply(b);
      },
    );
    expect(report['complete'], false);
    expect(report['stopped'], anyOf('deadline', 'rootDeadline', 'pending'));
    expect(report['outcomes'].containsKey('C/pair'), false);
  });

  test('已预留未收到结果时 SIGKILL，重开只能核账，不重派', () async {
    final config = (await Isolate.packageConfig)!.toFilePath();
    final p = await Process.start(Platform.resolvedExecutable, [
      '--disable-dart-dev',
      '--packages=$config',
      'agent/test/harness/h6/worker.dart',
    ]);
    final errors = p.stderr.transform(utf8.decoder).join();
    late String ticket;
    try {
      ticket = await p.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first
          .timeout(const Duration(seconds: 20));
    } finally {
      p.kill(ProcessSignal.sigkill);
    }
    expect(await p.exitCode, -9);
    expect(await errors, isEmpty);
    final f = RunFile.fromTicket(ticket);
    final state = TrialJournal.inspect(f);
    expect(state['complete'], false);
    expect(state['outcomes']['write-off']['kind'], 'interrupted');
    expect(state['heldMicroCny'], 49152);
    expect(state['unknown'], 1);
    expect(
      () => TrialJournal.create(f, trialPlan(TrialBatch.l0), () => 0),
      throwsA(isA<Denied>()),
    );
    expect(TrialJournal.inspect(f), state);
  });

  for (final sql in [
    'DELETE FROM attempts',
    'UPDATE attempts SET receipt=NULL',
    'UPDATE batch SET manifest="{}"',
    'DELETE FROM roots',
  ]) {
    test('账本损坏拒绝复核 $sql', () async {
      final file = RunFile.create();
      await rehearse(TrialBatch.l0, file);
      final db = sqlite3.open(_path(file));
      try {
        db.execute(sql);
      } finally {
        db.dispose();
      }
      expect(() => TrialJournal.inspect(file), throwsA(isA<Denied>()));
    });
  }
  test('工具观察使完整报文超过预算时，下一步不进入模拟传输', () async {
    var calls = 0;
    final result = await rehearse(
      TrialBatch.l1,
      RunFile.create(),
      reply: (b) async {
        calls++;
        return decision(b, {
          'kind': 'tool',
          'name': 'diff',
          'args': {'replacement': '雨' * 2600},
        });
      },
    );
    expect(calls, 1);
    expect(result['stopped'], 'input');
    expect(result['attempts'], hasLength(1));
    expect(result['outcomes']['C/short']['kind'], 'failed');
  });
}
