import 'dart:async';
import 'dart:convert';
import 'package:novel_agent/src/harness/harness.dart';
import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_agent/src/harness/materials.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_agent/src/harness/skills.dart';
import 'package:novel_agent/src/model.dart' show OfflineDecisionModel;
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';
import '../door.dart';
import '../transport_test.dart' show prompt, reply;
import 'scenario.dart';
import 'delegation_test.dart' show run;

void main() {
  test('仅主创获准的片段不可进入限定调查目录、搜索、初始引文或补充', () async {
    final t = teamFor(
      (input) async {
        if (observed(input, 'read').isEmpty) {
          return tool('read', input['catalog'].last);
        }
        final jobs = observed(input, 'spawn');
        if (jobs.isEmpty) return spawn('private', refs: ['ref-4']);
        expect(jobs.first['gap'], 'invalidEvidence');
        if (jobs.length == 1) return spawn('allowed');
        final id = jobs.last['run'];
        if (observed(input, 'send').isEmpty) {
          return call('send', 'note', {'run': id, 'ref': 'ref-4'});
        }
        expect(observed(input, 'send').single['gap'], 'invalidEvidence');
        if (observed(input, 'wait').isEmpty) return waitFor(id);
        return say('answer', '核对完成');
      },
      driver: (_, _) => (
        model: null,
        script: (input) async {
          expect(input['catalog'].single['version'], 'v4');
          if (observed(input, 'search').isEmpty) {
            return tool('search', {'query': 'E'});
          }
          expect(observed(input, 'search').single['matches'], isEmpty);
          return say('answer', '未读到');
        },
      ),
    );
    expect((await run(t))['kind'], 'answer');
    final runId = t.ledger.jobs.single['run'];
    expect(jsonEncode(t.trace(runId)), isNot(contains('SECRET')));
    expect(jsonEncode(t.leader.trace), contains('plan-SECRET'));
    expect(t.ledger.events.where((e) => e['kind'] == 'send'), isEmpty);
  });

  test('调查只读到第四章时不带第八章选段与差异能力', () async {
    final t = teamFor(
      (input) async {
        if (observed(input, 'spawn').isEmpty) {
          final request = spawn('cutoff', question: '只读第四章');
          request['args']['until'] = 4;
          request['args'].remove('preset');
          return request;
        }
        if (observed(input, 'wait').isEmpty) {
          return waitFor(observed(input, 'spawn').single['run']);
        }
        return say('answer', '已核对');
      },
      driver: (_, _) => (
        model: null,
        script: (input) async {
          expect(input.containsKey('selection'), false);
          expect(jsonEncode(input), isNot(contains('阿澄')));
          expect(input['tools'].map((t) => t['name']), isNot(contains('diff')));
          return reader(input);
        },
      ),
    );
    expect((await run(t))['kind'], 'answer');
  });

  test('同一 r42 换稿后，旧报告不能用于最终答复', () async {
    late Delegation t;
    t = teamFor(
      lead,
      onEvent: (e) {
        if (e == 'review') {
          t.changeCandidate(Selection('book', 'chapter8', 'v8', '新稿', 0, 2));
        }
      },
    );
    expect((await run(t))['reason'], 'candidateChanged');
    expect(t.ledger.jobs.single['revoked'], 1);
    expect(t.ledger.scope['revision'], 42);
  });

  test('报告分列依据、反例和未知，伪造反例不得进入主创输入', () async {
    for (final forged in [false, true]) {
      final t = teamFor(
        (input) async {
          final jobs = observed(input, 'spawn');
          if (jobs.isEmpty) return spawn('verify');
          final deliveries = observed(input, 'wait');
          if (deliveries.isEmpty) return waitFor(jobs.single['run']);
          final observation = deliveries.single;
          if (forged) {
            expect(observation['gap'], 'missing');
          } else {
            final report = observation['report'];
            expect(
              report['counterEvidence'].single['text'],
              passage().visible['text'],
            );
            expect(report['evidence'].single['quote'], unique);
            expect(report['gaps'], ['未核对其他章节']);
          }
          return say('answer', '已核对');
        },
        driver: (_, _) => (
          model: null,
          script: (input) async {
            if (observed(input, 'read').isEmpty) {
              return tool('read', input['catalog'].first);
            }
            if (observed(input, 'selection').isEmpty) {
              return tool('selection', {});
            }
            return {
              'kind': 'report',
              'text': '两处需要分别解释',
              'refs': ['e1'],
              'counterRefs': [forged ? 'fiction' : 'e2'],
              'gaps': ['未核对其他章节'],
            };
          },
        ),
      );
      expect((await run(t))['kind'], 'answer');
    }
  });

  test('父级离线后回查已确认但未消费的报告，重开不触发推理', () async {
    final file = RunFile.create();
    final parent = scene(decide: lead, room: roomFor(unique), tools: 10);
    final store = RunLedger.create(
      file: file,
      scope: Delegation.scopeOf(parent),
      now: () => 1,
    );
    final t = Delegation(
      leader: parent,
      ledger: store,
      driver: (_, _) => (script: reader, model: null),
    );
    expect(
      () => Delegation(
        leader: scene(decide: lead, room: roomFor(unique)),
        ledger: store,
        driver: (_, _) => (script: reader, model: null),
      ),
      throwsA(isA<Denied>()),
    );
    expect((await parent.start())['kind'], 'answer');
    await t.drained;
    final item = store.accept(parent.id, 'supplemental', {
      'deadline': 9000,
    })['run'];
    store.claim(item);
    store.finish(item, {'kind': 'question', 'text': '哪一章？'});
    store.receive(parent.id, item);
    store.ack(parent.id, item);
    final count = store.charges.length;
    store.close();
    final reopened = RunLedger.reopen(file, () => 2);
    addTearDown(reopened.close);
    expect(reopened.inbox, [item]);
    expect(reopened.consume(parent.id, item)?['text'], '哪一章？');
    expect(reopened.inbox, isEmpty);
    expect(reopened.charges, hasLength(count));
    expect(reopened.jobs, hasLength(2));
  });

  test('首次盲读封存，禁自由追问与补充，受提示的模板追问另列', () async {
    final t = teamFor((input) async {
      final jobs = observed(input, 'spawn'), reports = observed(input, 'wait');
      if (jobs.isEmpty) return spawn('fresh', blind: true);
      final id = jobs.single['run'];
      if (reports.isEmpty) return waitFor(id);
      if (observed(input, 'send').isEmpty) {
        return call('send', 'note', {'run': id, 'ref': 'answer'});
      }
      final more = observed(input, 'followup');
      if (more.isEmpty) return follow(id, '是不是哥哥？');
      if (more.length == 1) {
        return call('followup', 'neutral', {'run': id, 'question': 'evidence'});
      }
      if (reports.length == 1) return waitFor(more.last['run']);
      expect(observed(input, 'send').single['gap'], 'blind');
      expect(more.first['gap'], 'blind');
      expect(reports.last['prompted'], true);
      expect(reports.first['prompted'], false);
      return say('answer', '已区分');
    }, requiredReaders: 1);
    expect((await run(t))['kind'], 'answer');
    final jobs = t.ledger.jobs;
    expect(jobs, hasLength(2));
    final followup = jsonEncode(t.trace(jobs.last['run']));
    expect(followup, isNot(contains('是不是哥哥')));
    expect(followup, contains('请区分初读和追问'));
    expect(jsonEncode(t.trace(jobs.first['run'])), isNot(contains('请区分初读和追问')));
  });

  test('母子模拟请求收权后均终止，新许可重建不复用原材料、方法和历史', () async {
    const marker = 'PRIVATE-SCOPE-7';
    Future<List<List<Json>>> attempt(bool revoked) async {
      final parent = <Json>[], child = <Json>[];
      final skill = Method.text(
        '视角',
        'v1',
        '查证',
        '原文',
        revoked ? marker : '可公开示例',
      );
      late Delegation t;
      final model = OfflineDecisionModel(
        work: 'book',
        respond: (wire) async {
          parent.add(wire);
          final input = prompt(wire);
          if (observed(input, 'skill').isEmpty) {
            return reply(tool('skill', skill.pin));
          }
          if (observed(input, 'read').isEmpty) {
            return reply(tool('read', input['catalog'].first));
          }
          final jobs = observed(input, 'spawn');
          if (jobs.isEmpty) return reply(spawn('check', refs: ['ref-4']));
          if (observed(input, 'wait').isEmpty) {
            return reply(waitFor(jobs.single['run']));
          }
          return reply(say('answer', '已完成'));
        },
      );
      t = teamFor(
        lead,
        permission: revoked ? 1 : 2,
        quote: revoked ? marker : unique,
        parentModel: model,
        skills: [skill],
        driver: (_, role) => (
          script: null,
          model: OfflineDecisionModel(
            work: 'book',
            role: role,
            respond: (wire) async {
              child.add(wire);
              final input = prompt(wire);
              if (observed(input, 'skill').isEmpty) {
                return reply(tool('skill', skill.pin));
              }
              if (revoked) t.leader.revoke(2);
              return reply(say('answer', '报告'));
            },
          ),
        ),
      );
      if (revoked) await t.leader.supplement('note', marker);
      final outcome = await run(t);
      expect(
        revoked ? outcome['reason'] : outcome['kind'],
        revoked ? 'revoked' : 'answer',
      );
      if (revoked) {
        expect(t.ledger.jobs.single['revoked'], 1);
        expect(t.ledger.events.where((e) => e['kind'] == 'consumed'), isEmpty);
      }
      return [parent, child];
    }

    final old = await attempt(true), current = await attempt(false);
    for (var i = 0; i < 2; i++) {
      expect(jsonEncode(old[i].last), contains(marker));
      expect(jsonEncode(current[i]), isNot(contains(marker)));
      expect(jsonEncode(current[i]), contains(unique));
    }
  });

  test('等待中作者更正优先，停止不需要等待子级返回', () async {
    final started = Completer<void>(), response = Completer<Json>();
    final t = teamFor(
      lead,
      driver: (_, _) => (
        model: null,
        script: (_) async {
          started.complete();
          return response.future;
        },
      ),
    );
    final result = run(t);
    await started.future;
    await Future<void>.delayed(Duration.zero);
    expect(t.ledger.events.where((e) => e['kind'] == 'wait'), hasLength(1));
    t.leader.correct(8);
    expect((await result)['reason'], 'targetChanged');
    response.complete(say('answer', '迟到'));
    expect(t.ledger.jobs.single['revoked'], 1);
    expect(t.ledger.pending, hasLength(1));
  });

  test('接收后来源改版不能交付，预设或无预设都不能扩大工具权限', () async {
    var current = true;
    final t = teamFor(
      lead,
      room: roomFor(unique, current: () => current),
      onEvent: (kind) {
        if (kind == 'review') current = false;
      },
    );
    expect((await run(t))['reason'], 'staleReport');
    for (final preset in [null, 'evidence-v1']) {
      final other = teamFor(
        (input) async {
          final jobs = observed(input, 'spawn');
          if (jobs.isEmpty) return spawn('check', preset: preset);
          if (observed(input, 'wait').isEmpty) {
            return waitFor(jobs.single['run']);
          }
          expect(observed(input, 'wait').single['gap'], 'missing');
          return say('ask', '需要材料');
        },
        transfer: [Tool.selection],
        driver: (_, _) => (
          model: null,
          script: (input) async {
            expect(input['tools'].single['name'], 'selection');
            return tool('search', {'query': '秘密'});
          },
        ),
      );
      expect((await run(other))['kind'], 'ask');
      expect(
        other.trace(other.ledger.jobs.single['run']).last['reason'],
        'denied',
      );
    }
  });

  test('授权试稿仅交付候选，普通调查不可写稿，正文和权限保持不变', () async {
    for (final draft in [true, false]) {
      final t = teamFor(
        (input) async {
          final jobs = observed(input, 'spawn');
          if (jobs.isEmpty) {
            return spawn('try', output: draft ? 'draft' : 'observation');
          }
          if (observed(input, 'wait').isEmpty) {
            return waitFor(jobs.single['run']);
          }
          final result = observed(input, 'wait').single;
          if (draft) {
            expect(result['report']['kind'], 'candidate');
            expect(result['report']['text'], '只响了一声。');
          } else {
            expect(result['gap'], 'missing');
          }
          return say('answer', '只供比较');
        },
        draft: draft,
        driver: (_, role) {
          expect(role, draft ? ModelRole.edit : ModelRole.continuity);
          return (model: null, script: (_) async => say('replace', '只响了一声。'));
        },
      );
      expect((await run(t))['kind'], 'answer');
      expect(t.leader.selection.body, original);
      expect(t.ledger.scope['revision'], 42);
    }
  });

  test('脚本可以只查询或完全不委派；即使决策未等待，也终止未完成子级', () async {
    final direct = teamFor(doorPolicy);
    expect((await run(direct))['kind'], 'answer');
    expect(direct.ledger.jobs, isEmpty);
    final pending = Completer<Json>();
    final t = teamFor(
      (input) async => observed(input, 'spawn').isEmpty
          ? spawn('x')
          : say('answer', '现有证据足够'),
      driver: (_, _) => (model: null, script: (_) => pending.future),
    );
    expect((await run(t))['kind'], 'answer');
    pending.complete(say('answer', '迟到'));
    expect(t.ledger.jobs.single['revoked'], 1);
  });

  test('总请求两次，两个子会话竞争一次，未知占额，最后一次主创实际发送', () async {
    var sends = 0;
    final db = RunLedger.create(
      scope: const {'root': 'lead'},
      now: () => 0,
      limits: const Limits(requests: 2),
    );
    addTearDown(db.close);
    final children = [
      for (final k in ['first', 'second'])
        db.accept('lead', k, {'deadline': 5000})['run'] as String,
    ];
    for (final child in children) {
      db.claim(child);
    }
    Future<void> dispatch(String run) async {
      final model = OfflineDecisionModel(
        work: 'book',
        overrides: {'timeoutMs': run == 'lead' ? 5000 : 120},
        respond: (wire) async {
          sends++;
          if (run != 'lead') {
            await Future<void>.delayed(const Duration(milliseconds: 250));
          }
          return reply(say('answer', '合成结果'));
        },
      );
      try {
        await model.decide(
          {'goal': '本地演练'},
          (messages) => db.reserve(run, run, messages, 8192),
          (usage) {
            if (usage['attempt']['sent'] == true) db.settle(run, run, usage);
          },
        );
      } on FormatException {
        if (run == 'lead') rethrow;
      }
    }

    await Future.wait(children.map(dispatch));
    expect(sends, 1);
    await Future.wait(children.map(dispatch));
    expect(sends, 1);
    await dispatch('lead');
    expect(sends, 2);
    expect(db.charges.map((e) => e['status']), ['unknown', 'settled']);
  });
}
