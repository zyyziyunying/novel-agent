import 'dart:async';

import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_agent/src/harness/trial.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

const root = 'C/short';
const usage = {
  'prompt_tokens': 101,
  'completion_tokens': 2,
  'total_tokens': 103,
};
Matcher denied(String reason) =>
    throwsA(isA<Denied>().having((e) => e.reason, 'reason', reason));
void main() {
  Json limits([Json changes = const {}]) => {
    ...trialPlan(TrialBatch.l1),
    ...changes,
  };
  TrialJournal open([Json changes = const {}, int Function()? clock]) {
    final j = TrialJournal.create(
      RunFile.create(),
      limits(changes),
      clock ?? () => 0,
    );
    addTearDown(j.close);
    j.begin(root);
    return j;
  }

  Json snapshot(TrialJournal j) => {
    'bound': 8192,
    'body': {'messages': []},
    'plan': j.fingerprint,
    'role': 'discussion',
    'binding': digest(j.plan['tasks'].first['bindings']['discussion']),
  };

  test('两批预算按未命中最高费率独立预留，单次向上取整', () {
    final smoke = trialPlan(TrialBatch.l0);
    expect(smoke['requests'], 2);
    expect(smoke['worstMicroCny'], 98304);
    final p = limits();
    expect(p['requests'], 54);
    expect(p['worstMicroCny'], 1327104);
    expect(p['inputTokens'], 442368);
    expect(p['outputTokens'], 55296);
    expect(trialMicroCny(101, 2, cached: 101), 21);
    expect(trialMicroCny(101, 2, cached: 100), 22);
  });
  for (final change in <Json>[
    {'live': true},
    {'mode': 'live'},
    {'model': 'unknown'},
    {'currency': 'USD'},
    {'price': 'stale'},
    {
      'perMillion': {'miss': 1},
    },
    {'retries': 1},
    {'maxMicroCny': null},
    {'inputBound': 'estimate'},
    {'liveInputVerified': true},
    {'inputPerCall': 8193},
  ]) {
    test('拒绝未知或越权配置 ${change.keys.single}', () {
      expect(() => open(change), denied('policy'));
    });
  }
  for (final (limit, cap, reason) in [
    ('maxMicroCny', 24576, 'money'),
    ('requests', 1, 'requests'),
    ('outputTokens', 1024, 'tokens'),
    ('inputTokens', 8192, 'tokens'),
  ]) {
    test('并发争抢最后一份 $limit，两笔只有一笔获准且在途占额', () async {
      final j = open({limit: cap});
      final start = Completer<void>();
      Future<String> claim(String id) async {
        await start.future;
        try {
          j.reserve(root, id, snapshot(j));
          return 'reserved';
        } on Denied catch (e) {
          return e.reason;
        }
      }

      final both = Future.wait([claim('one'), claim('two')]);
      start.complete();
      expect(await both, unorderedEquals(['reserved', reason]));
      final report = j.report();
      expect(report['heldMicroCny'], 24576);
      expect(report['heldInputTokens'], 8192);
      expect(report['heldOutputTokens'], 1024);
      expect(report['attempts'], hasLength(1));
    });
  }
  test('冻结计划独立于调用者，拒绝换绑、超限及重复尝试', () {
    final j = open();
    final copy = j.plan;
    copy['maxMicroCny'] = 0;
    expect(j.plan['maxMicroCny'], 5000000);
    final snap = snapshot(j);
    expect(
      () => j.reserve(root, 'r', {...snap, 'binding': 'foreign'}),
      denied('binding'),
    );
    expect(
      () => j.reserve(root, 'r', {...snap, 'bound': 8193}),
      denied('input'),
    );
    expect(j.report()['attempts'], isEmpty);
    j.reserve(root, 'r', snap);
    expect(() => j.reserve(root, 'r', snap), denied('duplicate'));
    j.settle('r', 'ok', usage);
    expect(() => j.settle('r', 'ok', usage), denied('settled'));
    expect(j.report()['knownMicroCny'], 218);
  });
  test('一笔未知停批，并发另一笔正常结算也不能重开', () {
    final j = open();
    j.reserve(root, 'first', snapshot(j));
    j.reserve(root, 'second', snapshot(j));
    j.settle('first', 'timeout', null);
    j.settle('second', 'ok', usage);
    expect(() => j.reserve(root, 'third', snapshot(j)), denied('stopped'));
    expect(j.report()['heldMicroCny'], 24576);
    expect(j.report()['knownMicroCny'], 218);
  });
  for (final (limit, ms, reason) in [
    ('callMs', 60000, 'deadline'),
    ('rootMs', 180000, 'rootDeadline'),
    ('batchMs', 2160000, 'batchDeadline'),
  ]) {
    test('$limit 精确截止时拒绝，迟到不能恢复余额', () {
      var clock = 0;
      final j = open({}, () => clock);
      final snap = snapshot(j);
      if (limit == 'callMs') j.reserve(root, 'slot', snap);
      clock = ms;
      if (limit != 'callMs') {
        expect(() => j.reserve(root, 'other', snap), denied(reason));
        expect(j.report()['attempts'], isEmpty);
      } else {
        j.settle('slot', 'ok', usage);
        expect(j.stopped, reason);
        expect(j.report()['heldMicroCny'], 24576);
      }
    });
  }
}
