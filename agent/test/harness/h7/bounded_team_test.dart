import 'dart:convert';

import 'package:novel_agent/src/harness/bounded_context.dart';
import 'package:novel_agent/src/harness/harness.dart';
import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_agent/src/harness/materials.dart';
import 'package:novel_agent/src/harness/run_record.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import '../../../tool/h7_bounded.dart' show budget;
import '../door.dart';
import '../h2/scenario.dart';

void main() {
  test('真实宿主循环换段两次，双盲读逆序领取，私有材料不转授，等待后逐份处置', () async {
    final secret = "私有线索一二三四五六七八九十，${'旧' * 1450}";
    final room = ReadingRoom('book', 8, [
      Passage(
        work: 'book',
        chapter: 4,
        version: 'v4',
        start: 0,
        end: secret.length,
        load: () => secret,
      ),
    ]);
    final rows = <Json>[], children = <Json>[];
    final window = BoundedContext(onMeasure: rows.add);
    late RunRecords records;
    var n = 0;
    final h = Harness(
      id: 'lead',
      workspace: 'lab',
      revision: 3,
      goal: goal,
      target: 1,
      permission: 1,
      selection: passage(),
      room: room,
      now: () => 0,
      deadline: 10000,
      newReference: references('p'),
      maxSteps: 20,
      maxTools: 18,
      decide: (raw) => records.decide(
        'lead',
        raw,
        (view) async {
          final i = n++;
          expect(view['history'].first['author'], '未核实前不透露身份。');
          if (i < 10) return tool('search', {'query': secret[4 + i]});
          if (i == 10) return spawn('one', blind: true);
          if (i == 11) return spawn('two', blind: true);
          if (i == 12) return waitFor('r2');
          if (i == 13) return waitFor('r1');
          if (i == 14) return spawn('deny', refs: ['p']);
          if (i == 15) {
            expect(observed(view, 'spawn').last['gap'], 'privateMaterial');
            return say('ask', '是否保留分歧？');
          }
          final reports = observed(view, 'wait');
          expect(reports.map((r) => r['run']), ['r2', 'r1']);
          expect(reports.map((r) => r['report']['text']), ['偶然', '熟悉']);
          expect(view['history'].last['author'], '保留。');
          return {
            ...say('answer', '保留两种解释', ['r1/e1']),
            'uses': [
              {'run': 'r1', 'adopt': true, 'reason': '节奏和原文相同'},
              {'run': 'r2', 'adopt': false, 'reason': '保留另一种可能'},
            ],
          };
        },
        view: ReplayView.aliases,
        bounded: (
          window: window,
          budget: () => budget(14500),
          requiredRefs: <String>{},
          verify: (ref, pin) =>
              ref == 'r1/e1' &&
              pin['text'] == passage().visible['text'] &&
              pin['version'] == 'v8',
        ),
      ),
    );
    final db = RunLedger.create(scope: Delegation.scopeOf(h), now: h.now);
    addTearDown(db.close);
    var count = 0;
    final t = Delegation(
      leader: h,
      ledger: db,
      protectPrivateReads: true,
      driver: (id, role) {
        final response = ++count == 1 ? '熟悉' : '偶然';
        final child = BoundedContext(onMeasure: children.add);
        return (
          model: null,
          script: (raw) => records.decide(
            id,
            raw,
            (view) async {
              expect(jsonEncode(view), isNot(contains('私有线索')));
              expect(jsonEncode(view), isNot(contains('未核实前')));
              expect(jsonEncode(view), isNot(contains('另一种可能')));
              if (view['history'].isEmpty) return tool('selection', {});
              return say('answer', response, ['e1']);
            },
            bounded: (
              window: child,
              budget: () => budget(8192),
              requiredRefs: <String>{},
              verify: (ref, pin) => pin['text'] == passage().visible['text'],
            ),
          ),
        );
      },
    );
    records = RunRecords(t);
    await h.supplement('note', '未核实前不透露身份。');
    final wait = await h.start();
    expect(wait['kind'], 'ask', reason: wait.toString());
    final result = await h.wake('wake', '保留。');
    await t.drained;
    expect(result['kind'], 'answer', reason: result.toString());
    expect(children, hasLength(4));
    expect(children.every((m) => m['marks'].isEmpty), isTrue);
    expect(rows.where((m) => m['replaced']).length, greaterThanOrEqualTo(2));
    expect(rows.every((m) => m['units'] <= 14500), isTrue);
    expect(
      records.evidenceFor('lead')['reports'].map((r) => r['use']['adopt']),
      [false, true],
    );
    expect(records.auditFor('lead')['pins'].first['share'], isNull);
    expect(records.evidenceFor('lead')['sources'], hasLength(10));
    expect(db.jobs, hasLength(2));
  });
}
