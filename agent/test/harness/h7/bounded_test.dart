import 'dart:async';
import 'dart:convert';

import 'package:novel_agent/src/harness/bounded_context.dart';
import 'package:novel_agent/src/harness/context_wire.dart';
import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import '../../../tool/h7_bounded.dart';
import '../door.dart';

Matcher denied(String reason) =>
    throwsA(isA<Denied>().having((e) => e.reason, 'reason', reason));

void main() {
  late Json task;
  late List<Json> raw;
  final scope = binding();
  setUp(() async {
    final f = await fixture(100, 20);
    task = f.task;
    raw = f.events;
  });

  ContextFrame frame(
    int n, {
    ContextBinding? id,
    InputBudget? cap,
    Set<String> refs = const {},
    List<Json>? data,
    Set<int> protected = const {},
    int? time,
    Json? fixed,
  }) {
    final b = id ?? scope;
    return ContextFrame(
      binding: b,
      task: fixed ?? {...task, 'permission': b.permission},
      events: [
        for (final (i, e) in (data ?? raw.take(n)).indexed)
          ContextEvent(b, i + 1, e, protected: protected.contains(i + 1)),
      ],
      remaining: {
        'time': time ?? 100 - n,
        'tools': 30 - n,
        'decisions': 31 - n,
        'readUnitsPerQuery': 4096,
      },
      budget: cap ?? budget(16384),
      requiredRefs: refs,
    );
  }

  Future<Json> answer(Json input) async => say('answer', '收到');
  bool valid(String ref, Json pin) => pin['ref'] == ref;
  Future<Json> send(BoundedContext w, ContextFrame f) =>
      w.decide(read: (_) => f, verify: valid, script: answer);

  test('输入上限分别受窗口、收尾预留、并发占额与单次额度约束', () {
    InputBudget limit(int single, int window, int remaining) => InputBudget(
      single: single,
      window: window,
      output: 2048,
      margin: 128,
      remaining: remaining,
      reserved: 1000,
      finish: 200,
    );
    expect(limit(10000, 15000, 13000).limit, 10000);
    expect(limit(10000, 10000, 13000).limit, 7824);
    expect(limit(10000, 15000, 9999).limit, 8799);
    expect(limit(10000, 1000, 200).limit, 0);
    expect(() => limit(-1, 5000, 10000), throwsFormatException);
  });

  test('不能仅按历史计量，完整报文在硬限处可发，少一个单元即停', () async {
    late Json row;
    await send(BoundedContext(onMeasure: (v) => row = v), frame(2));
    final int exact = row['units'];
    await send(BoundedContext(), frame(2, cap: budget(exact)));
    await expectLater(
      send(BoundedContext(), frame(2, cap: budget(exact - 1))),
      denied('inputLimit'),
    );
    final big = frame(0, fixed: {...task, 'goal': '必须保留。' * 5000});
    await expectLater(send(BoundedContext(), big), denied('inputLimit'));
  });

  test('H7.1 同轨迹三档压力。至少两次换段，重建相同，超限不交给脚本', () async {
    Future<List<Json>> run(int cap) =>
        replay(100, 20, policy: Breakpoints.spaced, cap: cap, compress: true);
    final short = await run(8192);
    expect(short, hasLength(2));
    expect(short.last['simulated'], isFalse);
    final full = await replay(
      100,
      20,
      policy: Breakpoints.spaced,
      cap: 1000000,
      compress: false,
    );
    int total(List<Json> rows) =>
        rows.fold<int>(0, (s, r) => s + (r['units'] as int));
    for (final cap in [16384, 32768]) {
      final rows = await run(cap);
      expect(rows, hasLength(20));
      expect(total(rows), lessThan(total(full)));
      expect(
        rows.where((r) => r['replaced']),
        hasLength(greaterThanOrEqualTo(2)),
      );
      expect(rows.every((r) => r['units'] <= cap && r['simulated']), isTrue);
      final again = await run(cap);
      for (final row in [...rows, ...again]) {
        row.remove('buildUs');
      }
      expect(rows, again);
    }
  });

  test('最早必要引文、作者原话、问题、冲突和未闭合动作不折叠', () async {
    final keep = [
      {'author': '只写听说，勿改姓名。'},
      {'decision': say('ask', '是否需要再查？')},
      {'conflict': '另一份证词尚未复查'},
      {
        'decision': tool('search', {'query': '尚未结算'}),
      },
    ];
    final f = frame(
      12,
      data: [...keep, ...raw.take(12)],
      refs: {'e1'},
      protected: {4},
    );
    await BoundedContext().decide(
      read: (_) => f,
      verify: valid,
      script: (view) async {
        final h = view['history'] as List;
        expect(h.take(4), keep);
        expect(h[4], raw.first);
        expect(h[5]['navigationOnly']['first'], 6);
        expect(h[5]['navigationOnly']['last'], 14);
        expect(h[5]['navigationOnly']['gap'], isNotNull);
        expect(jsonEncode(h[5]), isNot(contains('quote')));
        expect(h.sublist(h.length - 2), raw.sublist(10, 12));
        expect(view['selection'], task['selection']);
        return say('answer', '有原文', ['e1']);
      },
    );
  });

  test('旧证据重新成为必需项时从原事件恢复，定位本身不能作为引文', () async {
    final w = BoundedContext();
    await send(w, frame(9));
    final pinned = frame(10, refs: {'e2'});
    await w.decide(
      read: (_) => pinned,
      verify: valid,
      script: (v) async {
        expect(v['history'][1], equals(raw[1]));
        return say('answer', '已核验', ['e2']);
      },
    );
    final f = frame(9);
    await expectLater(
      BoundedContext().decide(
        read: (_) => f,
        verify: valid,
        script: (_) async => say('answer', '冒用早期引用', ['e2']),
      ),
      denied('evidenceGap'),
    );
    await expectLater(
      send(BoundedContext(), frame(4, refs: {'no-such-ref'})),
      denied('evidenceGap'),
    );
  });

  test('补读被拒、校验后又失效、未收到的报告都不得交稿', () async {
    final f = frame(8, refs: {'e8'});
    for (final allowed in [0, 1, 2]) {
      var n = 0;
      await expectLater(
        BoundedContext().decide(
          read: (_) => f,
          verify: (_, _) => n++ < allowed,
          script: (_) async => say('answer', '原句', ['e8']),
        ),
        denied('evidenceGap'),
      );
    }
    await expectLater(
      BoundedContext().decide(
        read: (_) => f,
        verify: valid,
        script: (_) async => {
          ...say('answer', '采用虚构报告'),
          'uses': [
            {'run': 'r1', 'adopt': true, 'reason': '不存在'},
          ],
        },
      ),
      denied('invalidReport'),
    );
  });

  test('准备期间只追加合法尾部，各补一次，按最终余额复算', () async {
    final a = frame(8), b = frame(10, time: 7);
    late Json row;
    await BoundedContext(onMeasure: (v) => row = v).decide(
      read: (phase) => phase == ContextPhase.freeze ? a : b,
      verify: valid,
      script: (view) async {
        expect(view['remaining']['time'], 7);
        expect(view['remaining']['decisions'], 21);
        expect(view['history'].last, raw[9]);
        expect(
          view['history'].where(
            (e) => e['observation']?['matches']?.first['ref'] == 'e9',
          ),
          hasLength(1),
        );
        return say('answer', '已更新');
      },
    );
    expect(row['appended'], 2);
    final smaller = frame(10, cap: budget(16384, remaining: 4000));
    await expectLater(
      BoundedContext().decide(
        read: (phase) => phase == ContextPhase.freeze ? a : smaller,
        verify: valid,
        script: (_) async => fail('不得发送'),
      ),
      denied('inputLimit'),
    );
  });

  for (final phase in [
    ContextPhase.publish,
    ContextPhase.send,
    ContextPhase.receive,
    ContextPhase.deliver,
  ]) {
    test('在 ${phase.name} 撤权即废止，旧实例禁止再使用', () async {
      final w = BoundedContext();
      final a = frame(7), b = frame(7, id: binding(permission: 2));
      await expectLater(
        w.decide(
          read: (p) => p == phase ? b : a,
          script: answer,
          verify: valid,
        ),
        denied(
          phase == ContextPhase.publish ? 'historyConflict' : 'staleProjection',
        ),
      );
      await expectLater(send(w, a), denied('staleProjection'));
    });
  }

  test('保护指定的中间观察，未决委派仍保留，脚本改写副本不能污染下一轮', () async {
    final w = BoundedContext();
    final data = [
      ...raw.take(3),
      {
        'decision': {
          'kind': 'delegate',
          'name': 'wait',
          'args': {'key': 'w', 'run': 'r2'},
        },
      },
      ...raw.skip(3).take(6),
    ];
    final f = frame(10, data: data, protected: {2});
    for (var i = 0; i < 2; i++) {
      await w.decide(
        read: (_) => f,
        verify: valid,
        script: (view) async {
          final h = view['history'] as List;
          expect(h, contains(equals(raw[1])));
          expect(h, contains(equals(data[3])));
          h.clear();
          return answer(view);
        },
      );
    }
  });

  test('授权检查失败或发布后额度收紧必须停在脚本前', () async {
    final f = frame(2);
    final tighter = frame(2, cap: budget(8192));
    await expectLater(
      BoundedContext().decide(
        read: (p) => p == ContextPhase.send ? tighter : f,
        script: (_) async => fail('不可派发'),
        verify: valid,
      ),
      denied('staleProjection'),
    );
    await expectLater(
      BoundedContext().decide(
        read: (_) => f,
        script: (_) async => fail('不可派发'),
        verify: valid,
        permits: (_) => false,
      ),
      denied('visibility'),
    );
  });

  test('迟到结果不污染已换段的运行，之后仍可追加', () async {
    final w = BoundedContext();
    final signal = Completer<Json>();
    final a = frame(3);
    final late = w.decide(
      read: (_) => a,
      verify: valid,
      script: (_) => signal.future,
    );
    await send(w, frame(8));
    signal.complete(say('answer', '过期'));
    await expectLater(late, denied('staleProjection'));
    await send(w, frame(9));
  });

  test('同游标冲突、未知记录、跨运行、版本及方法变化和缺档均拒绝', () async {
    for (final b in [
      binding(run: 'new'),
      binding(revision: '2'),
      binding(methods: 'other'),
    ]) {
      final w = BoundedContext();
      await send(w, frame(5));
      await expectLater(send(w, frame(6, id: b)), denied('historyConflict'));
    }
    final w = BoundedContext();
    await send(w, frame(4));
    await expectLater(
      send(w, frame(4, data: raw.reversed.take(4).toList())),
      denied('historyConflict'),
    );
    expect(
      () => ContextEvent(scope, 1, {'navigationOnly': {}}),
      throwsA(isA<Denied>()),
    );
    expect(
      () => frame(
        2,
        data: [
          {'unknown': 1},
        ],
      ),
      throwsA(isA<Denied>()),
    );
    expect(
      () => ContextFrame(
        binding: scope,
        task: task,
        events: [ContextEvent(scope, 2, raw.first)],
        remaining: {},
        budget: budget(30000),
      ),
      throwsA(isA<Denied>()),
    );
    raw.first['observation']['matches'].first['quote'] = '伪造';
    expect(() => frame(1), throwsA(isA<Denied>()));
  });

  test('稀疏断点只累计已到达的完整组，尾部和读者零标记', () {
    final events = <Json>[
      {'author': '补充'},
      ...raw.take(7),
    ];
    for (var n = 0; n <= events.length; n++) {
      final input = {
        ...task,
        'history': events.take(n).toList(),
        'remaining': {'time': 20 - n},
      };
      final sparse = ContextWire.build(input, Breakpoints.spaced, child: false);
      final fixed = ContextWire.build(
        input,
        Breakpoints.firstThree,
        child: false,
      );
      expect(sparse.marks, [1, if (n >= 2) 3, if (n >= 4) 5, if (n >= 8) 9]);
      expect(fixed.marks, [1, if (n >= 1) 2, if (n >= 2) 3, if (n >= 3) 4]);
      expect(sparse.plain, fixed.plain);
      expect(sparse.count['input'].last['content'], isA<String>());
      sparse.verify(input, Breakpoints.spaced, child: false);
      final child = ContextWire.build(input, Breakpoints.spaced, child: true);
      expect(child.marks, isEmpty);
      expect(child.count['input'], hasLength(n + 3));
    }
  });

  test('报文配对拒绝移动标记、改写生成和篡改两边共同内容', () {
    final view = {
      ...task,
      'history': raw.take(4).toList(),
      'remaining': {'time': 10},
    };
    for (final change in <void Function(ContextWire)>[
      (w) => w.generation['max_output_tokens'] = 1,
      (w) => w.count['input'][2]['content'].first['text'] = '篡改',
      (w) => w.count['input'].last['content'] = w.count['input'][1]['content'],
      (w) => w.count['input'][1]['content'] = w.plain['input'][1]['content'],
    ]) {
      final wire = ContextWire.build(view, Breakpoints.spaced, child: false);
      change(wire);
      expect(
        () => wire.verify(view, Breakpoints.spaced, child: false),
        throwsFormatException,
      );
    }
  });
}
