import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:novel_agent/src/harness/harness.dart';
import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_agent/src/harness/skills.dart';
import 'package:novel_agent/src/model.dart' show OfflineDecisionModel;
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import '../door.dart';
import '../transport_test.dart' show prompt, reply;
import 'scenario.dart';

Future<Json> run(Delegation t) async {
  addTearDown(t.ledger.close);
  final result = await t.leader.start();
  await t.drained;
  return result;
}

void main() {
  test('同一权限与题面，只改第四章，允许零委派和临时独立问题', () async {
    final a = teamFor(lead, quote: shared), b = teamFor(lead);
    expect((await run(a))['kind'], 'answer');
    expect((await run(b))['kind'], 'answer');
    expect(a.ledger.jobs, isEmpty);
    final job = b.ledger.jobs.single;
    expect(job['spec']['refs'], ['ref-4']);
    expect(job['spec']['question'], contains(unique));
    expect(job['spec']['preset'], isNull);
    expect(jsonEncode(b.trace(job['run'])), isNot(contains('指向哥哥')));
    expect(
      a.leader.trace.firstWhere((e) => e['kind'] == 'decide')['input'],
      b.leader.trace.firstWhere((e) => e['kind'] == 'decide')['input'],
    );
  });

  test('同题同任务只变报告，分别保留、再查或裁决', () async {
    final specs = [];
    for (final response in ['保留', '不确定', '有分歧']) {
      final t = teamFor(
        lead,
        driver: (_, _) => (
          script: (input) async {
            final action = await reader(input);
            if (action['kind'] == 'answer') action['text'] = response;
            return action;
          },
          model: null,
        ),
      );
      final result = await run(t);
      specs.add(t.ledger.jobs.single['spec']);
      expect(result['kind'], response == '有分歧' ? 'ask' : 'answer');
      expect(
        t.leader.trace.where(
          (e) => e['decision']?['name'] == 'search' && e['kind'] == 'request',
        ),
        hasLength(response == '不确定' ? 1 : 0),
      );
    }
    expect(specs[0], specs[1]);
    expect(specs[1], specs[2]);
  });

  test('同用途双实例真正并行，模拟 HTTP 完整投影对隐藏标记不变，对可见引文敏感', () async {
    Future<List<Json>> experiment(String hidden, String quote) async {
      final wires = <String, List<Json>>{};
      final both = Completer<void>();
      final private = Method.text(
        '编辑-$hidden',
        '1',
        '摘要-$hidden',
        '规划',
        hidden,
      );
      final t = teamFor(
        (input) async {
          final q = await pair(input);
          if (q['name'] == 'spawn') q['args']['question'] = '谜底-$hidden';
          return q;
        },
        hidden: hidden,
        quote: quote,
        requiredReaders: 2,
        skills: [private],
        driver: (id, role) {
          expect(role, ModelRole.style);
          return (
            script: null,
            model: OfflineDecisionModel(
              work: 'book',
              role: role,
              respond: (wire) async {
                (wires[id] ??= []).add(wire);
                if (wires.length == 2 && !both.isCompleted) both.complete();
                await both.future;
                final result = await reader(prompt(wire));
                if (result['kind'] == 'answer') {
                  result['text'] = '独立反应-$id-$hidden';
                }
                return reply(result);
              },
            ),
          );
        },
      );
      await t.leader.supplement('note', '父历史-$hidden');
      final result = await run(t);
      expect(
        result['kind'],
        'answer',
        reason: t.ledger.events.map((e) => e['kind']).toString(),
      );
      expect(t.ledger.jobs.map((j) => j['session']).toSet(), hasLength(2));
      expect(wires.values.first, wires.values.last);
      final calls = wires.values.first;
      expect(calls, hasLength(2));
      expect(jsonEncode(calls), isNot(contains(hidden)));
      expect(jsonEncode(calls), isNot(contains('哥哥这么敲门。”是否')));
      expect(jsonEncode(calls.last), contains(quote));
      expect(
        t.ledger.charges.where((r) => r['status'] == 'settled'),
        hasLength(4),
      );
      return calls;
    }

    final a = await experiment('PRIVATE-A', unique);
    final b = await experiment('PRIVATE-B', unique);
    final c = await experiment('PRIVATE-C', shared);
    expect(a, b);
    expect(a.first, c.first);
    expect(a.last, isNot(c.last));
  });

  test('同子追问保留历史，新稿初读另建，子级自主选方法与工具', () async {
    final t = teamFor(
      (input) async {
        final jobs = observed(input, 'spawn'),
            reports = observed(input, 'wait');
        if (jobs.isEmpty) return spawn('custom', question: '哪种声响属于转述？');
        if (reports.isEmpty) return waitFor(jobs.single['run']);
        final more = observed(input, 'followup');
        if (more.isEmpty) return follow(jobs.single['run'], '有其他依据吗？');
        if (reports.length == 1) return waitFor(more.single['run']);
        if (jobs.length == 1) return spawn('fresh', blind: true);
        if (reports.length == 2) return waitFor(jobs.last['run']);
        return say('answer', '已比较');
      },
      driver: (_, role) => (
        model: null,
        script: (input) async {
          if (role == ModelRole.style) return reader(input);
          if ((input['history'] as List).any((e) => e['followup'] != null)) {
            expect(jsonEncode(input), contains('先注意到'));
            return say('answer', '暂无其他依据', ['e1']);
          }
          if (observed(input, 'skill').isEmpty) {
            return tool('skill', methods.first.pin);
          }
          return reader(input);
        },
      ),
    );
    expect((await run(t))['kind'], 'answer');
    final jobs = t.ledger.jobs;
    expect(jobs.map((e) => e['turn']), [1, 2, 1]);
    expect(jobs[0]['session'], jobs[1]['session']);
    expect(jobs[0]['session'], isNot(jobs[2]['session']));
    expect(jsonEncode(t.trace(jobs[2]['run'])), isNot(contains('隔墙的她')));
    expect(t.trace(jobs[1]['run']).first['turn'], 2);
  });

  test('作者禁止委派、递归创建、冒用跨树会话及缺少独立意见', () async {
    final direct = teamFor((input) async {
      expect(input.containsKey('collaboration'), isFalse);
      return say('replace', '门响了。');
    }, allowed: false);
    expect((await run(direct))['kind'], 'replace');
    expect(direct.ledger.jobs, isEmpty);
    final blocked = teamFor((_) async => spawn('x'), allowed: false);
    expect((await run(blocked))['reason'], 'denied');
    final missing = teamFor(
      (_) async => say('answer', '主创自评'),
      requiredReaders: 1,
    );
    expect((await run(missing))['reason'], 'missingIndependentReport');
    final t = teamFor(
      (input) async {
        if (observed(input, 'cancel').isEmpty) return cancel('foreign');
        expect(observed(input, 'cancel').single['gap'], 'foreignTask');
        return lead(input);
      },
      driver: (_, _) => (
        model: null,
        script: (input) async {
          expect(input.containsKey('collaboration'), isFalse);
          return spawn('again');
        },
      ),
    );
    expect((await run(t))['kind'], 'ask');
    expect(t.ledger.jobs, hasLength(1));
    expect(t.trace(t.ledger.jobs.single['run']).last['reason'], 'denied');
  });

  test('只取消一个在途调查，另一个正常交付，补材料不扩权', () async {
    final first = Completer<Json>();
    final t = teamFor(
      (input) async {
        if (observed(input, 'read').isEmpty) {
          return tool('read', input['catalog'].first);
        }
        final jobs = observed(input, 'spawn');
        if (jobs.length < 2) return spawn('investigate-${jobs.length}');
        if (observed(input, 'send').isEmpty) {
          return call('send', 'additional', {
            'run': jobs.first['run'],
            'ref': 'ref-4',
          });
        }
        if (observed(input, 'cancel').isEmpty) return cancel(jobs.first['run']);
        if (observed(input, 'wait').isEmpty) return waitFor(jobs.last['run']);
        return say('answer', '保留另一支');
      },
      driver: (id, _) => (
        model: null,
        script: id.endsWith('1') ? (_) => first.future : reader,
      ),
    );
    final result = await run(t);
    first.complete(say('answer', '迟到'));
    expect(result['kind'], 'answer');
    expect(t.ledger.jobs.map((j) => j['revoked']), [1, 0]);
    expect(
      t.ledger.events.singleWhere((e) => e['kind'] == 'send')['data']['active'],
      true,
    );
    expect(t.ledger.events.where((e) => e['kind'] == 'late'), hasLength(1));
  });

  test('真实模拟发送前共用限额，第二个请求不派发，主创仍能收尾', () async {
    var sent = 0;
    final t = teamFor(
      lead,
      limits: const Limits(requests: 2),
      driver: (_, role) => (
        script: null,
        model: OfflineDecisionModel(
          work: 'book',
          role: role,
          respond: (wire) async {
            sent++;
            return reply(await reader(prompt(wire)));
          },
        ),
      ),
    );
    expect((await run(t))['kind'], 'ask');
    expect(sent, 1);
    expect(t.trace(t.ledger.jobs.single['run']).last['reason'], 'requestLimit');
    expect(t.ledger.charges.where((r) => r['status'] != 'tool'), hasLength(1));
  });

  test('原尝试 429 后按原报文重试，旧尝试不可用', () async {
    final wires = <Json>[];
    final t = teamFor(
      (input) async {
        final jobs = observed(input, 'spawn'),
            reports = observed(input, 'wait');
        if (jobs.isEmpty) return spawn('investigate');
        if (reports.isEmpty) return waitFor(jobs.single['run']);
        final retries = observed(input, 'retry');
        if (retries.isEmpty) {
          return call('retry', 'retry', {'run': jobs.single['run']});
        }
        if (reports.length == 1) return waitFor(retries.single['run']);
        return say('answer', '已查明');
      },
      driver: (_, role) => (
        script: null,
        model: OfflineDecisionModel(
          work: 'book',
          role: role,
          respond: (wire) async {
            wires.add(wire);
            return wires.length == 1
                ? http.Response('{}', 429)
                : reply(say('answer', '查到了'));
          },
        ),
      ),
    );
    expect((await run(t))['kind'], 'answer');
    expect(wires, hasLength(2));
    expect(wires.first, wires.last);
    expect(t.ledger.jobs.map((j) => j['attempt']), [1, 2]);
    expect(t.ledger.jobs.first['revoked'], 1);
  });
}
