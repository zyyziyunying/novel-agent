import 'dart:convert';

import 'package:novel_agent/src/harness/harness.dart';
import 'package:novel_agent/src/harness/run_record.dart';
import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_agent/src/harness/materials.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:test/test.dart';

import '../door.dart';
import '../h2/scenario.dart';
import '../../../tool/h7_baseline.dart' show benchmark;

RunRecords experiment(
  Decide decide, {
  ReadingRoom? room,
  Decide child = reader,
}) {
  late RunRecords records;
  final h = Harness(
    id: 'probe',
    workspace: 'lab',
    revision: 1,
    goal: goal,
    target: 1,
    permission: 1,
    selection: passage(),
    room: room ?? roomFor(unique),
    now: () => 0,
    deadline: 10000,
    newReference: references('ref'),
    maxSteps: 12,
    maxTools: 10,
    decide: (input) =>
        records.decide('probe', input, decide, view: ReplayView.lastTwo),
  );
  final db = RunLedger.create(scope: Delegation.scopeOf(h), now: h.now);
  addTearDown(db.close);
  final team = Delegation(
    leader: h,
    ledger: db,
    protectPrivateReads: true,
    driver: (_, _) => (model: null, script: child),
  );
  records = RunRecords(
    team,
    sourceIds: const {('prose', 2, 'v-2'): 'host-only'},
  );
  return records;
}

void main() {
  test('拒绝冒用会话、更改任务头和再次派发已结束的输入', () async {
    late RunRecords records;
    var called = 0;
    final denied = throwsA(isA<Denied>());
    Future<Map<String, dynamic>> mustNotRun(Map<String, dynamic> input) async {
      called++;
      return say('answer', '错误');
    }

    records = experiment((input) async {
      await expectLater(records.decide('other', input, mustNotRun), denied);
      await expectLater(
        records.decide('probe', {...input, 'goal': '伪造'}, mustNotRun),
        denied,
      );
      return say('answer', '结束');
    });
    expect((await records.team.leader.start())['kind'], 'answer');
    final prior = records.team.leader.trace.firstWhere(
      (e) => e['kind'] == 'decide',
    )['input'];
    await expectLater(records.decide('probe', prior, mustNotRun), denied);
    expect(called, 0);
  });

  test('撤销子会话不回收短名，未消费的报告不能采用', () async {
    var i = 0;
    final t = experiment((input) async {
      switch (i++) {
        case 0:
          return spawn('a', blind: true);
        case 1:
          return cancel('r1');
        case 2:
          return spawn('b', blind: true);
        case 3:
          expect(observed(input, 'spawn').single['run'], 'r2');
          return waitFor('r2');
        default:
          return {
            ...say('answer', '不应交付'),
            'uses': [
              {'run': 'r1', 'adopt': true, 'reason': '无依据'},
            ],
          };
      }
    });
    expect((await t.team.leader.start())['reason'], 'invalidReport');
    await t.team.drained;
    expect(t.auditFor('probe')['reports'].single['alias'], 'r2');
    expect(
      t.team.ledger.events.where((e) => e['kind'] == 'consumed'),
      hasLength(1),
    );
  });

  test('追问继承原读取的归属，不能冒作主创亲读或转授', () async {
    var i = 0;
    final t = experiment((input) async {
      switch (i++) {
        case 0:
          return spawn('a', blind: true);
        case 1:
          return waitFor('r1');
        case 2:
          return follow('r1', 'evidence');
        case 3:
          return waitFor('r2');
        case 4:
          return spawn('foreign', refs: ['r2/e1']);
        default:
          expect(observed(input, 'spawn').single['gap'], 'invalidEvidence');
          return say('answer', '两次依据相同。', ['r1/e1', 'r2/e1']);
      }
    });
    expect((await t.team.leader.start())['kind'], 'answer');
    await t.team.drained;
    final first = t.team.ledger.jobs.first['run'],
        second = t.team.ledger.jobs.last['run'];
    expect(t.auditFor(second)['pins'].first['run'], first);
    final events = t.auditFor(second)['events'];
    expect(events.first['run'], first);
    expect(events.last['run'], second);
    expect(t.evidenceFor('probe')['sources'], isEmpty);
    expect(t.evidenceFor('probe')['reports'].map((r) => r['cited']), [
      true,
      true,
    ]);
    expect(() => t.historyFor('unrelated'), throwsA(isA<Denied>()));
  });

  test('正文稳定身份、半开区间与选段摘要只在宿主可见', () async {
    const text = '🌙两声';
    final room = ReadingRoom('book', 8, [
      Passage(
        work: 'book',
        chapter: 2,
        version: 'v-2',
        start: 9,
        end: 9 + text.length,
        load: () => text,
      ),
    ]);
    var i = 0;
    final t = experiment((input) async {
      expect(jsonEncode(input), isNot(contains('host-only')));
      return switch (i++) {
        0 => tool('selection', {}),
        1 => tool('read', input['catalog'].single),
        2 => tool('search', {'query': '未找到'}),
        _ => say('answer', '早期选段仍可核验', ['ref', 'ref-2']),
      };
    }, room: room);
    expect((await t.team.leader.start())['kind'], 'answer');
    final pins = t.auditFor('probe')['pins'];
    expect(pins.first['id'], 'chapter8');
    expect(pins.last['id'], 'host-only');
    expect(pins.last['start'], 9);
    expect(pins.last['end'], 13);
    expect(pins.last['digest'], digest(text));
    expect(t.evidenceFor('probe')['selectionCited'], isTrue);
  });

  test('同轨迹重复构造完整报文，独立测量全书、目录、正文读取及增量写入', () async {
    final rows = await benchmark(100, 5, repetitions: 2);
    expect(rows, hasLength(10));
    for (var i = 0; i < 5; i++) {
      final r = rows[i];
      expect(r['sha256'], rows[i + 5]['sha256']);
      expect(r['heads'], 100);
      expect(r['catalog']['bytes'], r['catalogBytes']);
      expect(r['readUnits'], 4000);
      expect(r['appendedBytes'], inInclusiveRange(1, 1000));
      expect(r['wire']['units'], greaterThan(r['projection']['units']));
      expect(r['history']['bytes'], greaterThan(r['history']['units']));
    }
    expect(rows[4]['wire']['bytes'], greaterThan(rows.first['wire']['bytes']));
  });
}
