import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:novel_agent/src/harness/evidence_window.dart';
import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import '../../../tool/h8_baseline.dart' as baseline;
import '../../../tool/h8_evidence.dart' as base;
import '../../../tool/h8_projection.dart' as driver;
import '../../s8_acceptance_test.dart' show fixture;
import 'evidence_cases.dart' as cases;

Matcher refusal(String code) =>
    throwsA(isA<Denied>().having((d) => d.reason, 'reason', code));
Json clone(Json data) => jsonDecode(jsonEncode(data));
Json original(Json event) =>
    Map<String, dynamic>.of(event['observation']['matches'].single)
      ..remove('ref');

void main() {
  Json read(String file) => jsonDecode(fixture(file).readAsStringSync());
  final plan = read('${base.archive}/cases.json');
  final checks = read('${driver.archive}/cases.json')['checks'] as Json;
  final String policy = read(
    'docs/research/runs/2026-12-31-h7-free-02/free.json',
  )['retrieval']['policy'];
  // Use non-BMP characters to exercise the UTF-16 limits independently of
  // the SQLite fixture. Every call constructs fresh, unshared event data.
  base.Trail trail({bool split = false, int length = 447}) {
    final probes = [
      for (var i = 1; i <= 24; i++)
        (
          query: '船$i',
          hit: <String, dynamic>{
            'chapter': i + 1,
            'version': 'v${i + 1}',
            'source': 'prose',
            'start': 13,
            'end': 13 + length,
            'quote': '船$i🚣'.padRight(length, '河'),
          },
          scan: 198000,
          locateUs: 0,
          readUs: 0,
        ),
    ];
    return base.Trail(plan, 100, probes, split: split, policy: policy);
  }

  Future<cases.Session> folded({
    RereadLimit limit = RereadLimit.twenty,
    int length = 447,
    FutureOr<Json> Function(Json)? reload,
  }) async {
    final t = trail(length: length);
    final s = cases.Session(t.task, quota: limit);
    for (final turn in t.turns.take(20)) {
      s.append(
        turn.event,
        reopen: () {
          final pin = original(turn.event);
          return reload == null ? pin : reload(pin);
        },
      );
    }
    await s.step();
    expect(s.window.hidden(2), isTrue);
    return s;
  }

  group('冻结专项题', () {
    late Map<String, Json> rows;
    setUpAll(() async {
      final child = await Process.run(Platform.resolvedExecutable, [
        '--disable-dart-dev',
        '--packages=${(await Isolate.packageConfig)!.toFilePath()}',
        fixture('agent/test/harness/h8/evidence_cases.dart').absolute.path,
      ], workingDirectory: fixture('agent').absolute.parent.path);
      expect(child.exitCode, 0, reason: child.stderr.toString());
      final output = LineSplitter.split(
        child.stdout as String,
      ).map((s) => jsonDecode(s) as Json).toList();
      expect(output.map((row) => row['id']), checks.keys);
      rows = {for (final item in output) item['id']: item};
    });
    test('旧目录不能回读，独立证据折叠后保留宿主依赖，显式点名只核回原片段', () {
      expect(rows['E01']!['latest'], '舟78');
      expect(rows['E01']!['old'], 'foreignLocation');
      expect(rows['E01']!['reread'], {'attempts': 0, 'units': 0});
      expect(rows['E02']!['dependencies'], 20);
      expect(rows['E02']!['reason'], 'evidenceGap');
      final recall = rows['E03']!;
      expect(recall['hiddenFrom'], lessThan(recall['at'] as int));
      expect(recall['pin'], {
        'chapter': 2,
        'version': 'v2',
        'start': 192,
        'end': 639,
        'source': 'prose',
      });
      expect(recall['calls'], 80);
      expect(recall['total'], lessThanOrEqualTo(960000));
      expect(recall['reread'], {'attempts': 1, 'units': 447});
    });
    test('点名、反证和引用同时保留，改口与缺证仅在实际回读后改变结论', () {
      expect(rows['E04']!['kept'], ['e2', 'e3', 'e4']);
      expect(rows['E05']!['answer'], endsWith(plan['correction']));
      expect(rows['E05']!['changed'], [
        1,
        2,
        6,
        8,
        13,
        15,
        20,
        22,
        27,
        29,
        34,
        36,
      ]);
      expect(rows['E06']!['before'], 'ask');
      expect(rows['E06']!['after'], 'answer');
    });
    test('旧版本、撤权、视角和争议阻止核回，相反报告不串用，准备中与在途更正均阻断', () {
      expect(rows['E07']!['reason'], 'draft_conflict');
      expect(rows['E08']!['disputedFact'], 'draft_conflict');
      expect(
        rows['E08']!['costs'],
        List.filled(3, {'attempts': 1, 'units': 0}),
      );
      expect(rows['E09']!['owners'], ['r2', 'r1']);
      expect(rows['E09']!['partial'], 'invalidReport');
      expect(rows['E09']!['borrowed'], 'evidenceGap');
      expect(rows['E10'], {
        'id': 'E10',
        'before': 'staleProjection',
        'calls': 0,
        'late': 'staleProjection',
      });
    });
    test('必需项超限不发出，额外回读额度不能重置或转借', () {
      expect(rows['E11']!['calls'], 0);
      expect(rows['E11']!['units'], greaterThan(16384));
      expect(rows['E12']!['limits'], List.filled(3, 'rereadLimit'));
      expect(rows['E12']!['costs'], [
        {'attempts': 0, 'units': 0},
        {'attempts': 1, 'units': 447},
        {'attempts': 2, 'units': 894},
        {'attempts': 2, 'units': 447},
        {'attempts': 1, 'units': 0},
      ]);
    });
  });

  test('来源正文、依赖清单和脚本视图不能被外部修改，导航不能再作为宿主事件', () async {
    final t = trail();
    final s = cases.Session(t.task);
    final raw = t.turns.first.event;
    s.append(raw);
    raw['observation']['matches'].single['quote'] = '篡改';
    t.task['goal'] = '改写目标';
    await s.step(response: cases.answer(['e1']));
    final before = digest(s.window.dependencies);
    s.window.dependencies['sources'].clear();
    s.view['history'].clear();
    await s.step(response: cases.answer(['e1']));
    expect(cases.refs(s.view), {'e1'});
    expect(s.view['goal'], plan['goal']);
    expect(digest(s.window.dependencies), before);
    expect(() => s.window.append(3, raw), refusal('eventConflict'));
    expect(
      () => s.append({
        'navigationOnly': {'first': 1, 'last': 1},
      }),
      refusal('unknownEvent'),
    );
    expect(() => s.append({'author': '未采用的密信'}), refusal('visibility'));
    expect(s.window.cursor, 1);
  });

  test('只在固定题中逐帧评分，正常交付锁定引用，解除一个理由不释放其他理由', () async {
    final t = trail();
    final s = cases.Session(t.task);
    for (final turn in t.turns.take(3)) {
      s.append(turn.event);
    }
    await s.step(response: cases.answer(['e2']), preview: false);
    s.window.retain('e2', EvidenceHold.author);
    s.window.resolve('e2', EvidenceHold.citation);
    expect(
      () => s.window.resolve('e2', EvidenceHold.citation),
      refusal('unknownHold'),
    );
    for (final turn in t.turns.skip(3).take(17)) {
      s.append(turn.event);
    }
    await s.step();
    expect(cases.refs(s.view), contains('e2'));
    expect(
      () => s.window.retain('e3', EvidenceHold.author),
      refusal('evidenceGap'),
    );
    await expectLater(
      s.step(response: cases.answer(['e3'])),
      refusal('evidenceGap'),
    );
    expect(s.cost, {'attempts': 0, 'units': 0});
  });

  test('目录从未读过的位置不能借核回获得引用，末次搜索的空目录撤销旧位置', () async {
    final t = trail(split: true);
    final s = cases.Session(t.task, split: true);
    final page = t.turns.first.event;
    expect(() => s.append(page, reopen: () => {}), refusal('invalidGrant'));
    for (final turn in t.turns.where(
      (v) => v.event['decision']['name'] == 'search',
    )) {
      s.append(turn.event);
    }
    s.append({
      'decision': cases.lookup('无人'),
      'observation': {
        'scanned': [],
        'matches': [],
        'truncated': false,
        'gap': 'noMatch。仅定位，未回读。未匹配不等于不存在。',
      },
    });
    await s.step(cap: 8192);
    expect(s.window.hidden(1), isTrue);
    await expectLater(s.window.recheck(s.scope, 1), refusal('evidenceGap'));
    await expectLater(
      s.step(response: t.turns.last.event['decision']),
      refusal('foreignLocation'),
    );
    expect(s.cost, {'attempts': 1, 'units': 0});
    expect(s.window.dependencies['sources'], isEmpty);
  });

  test('隐藏的依赖在准备后或脚本执行中失效，当前答复不能交付，也不能自动复活', () async {
    final t = trail();
    late cases.Session s;
    s = cases.Session(t.task, measured: () => s.pins.remove('e2'));
    for (final turn in t.turns.take(20)) {
      s.append(turn.event);
    }
    await expectLater(s.step(), refusal('evidenceGap'));
    expect(s.calls, 0);
    final q = await folded();
    final saved = q.pins['e2']!;
    await expectLater(
      q.step(
        preview: false,
        script: (view) async {
          expect(cases.refs(view), isNot(contains('e2')));
          q.pins.remove('e2');
          return cases.answer(['e1']);
        },
      ),
      refusal('evidenceGap'),
    );
    q.pins['e2'] = saved;
    await expectLater(q.step(), refusal('staleProjection'));
  });

  test('同版同长、换章、换范围或换版本均不能冒充旧引文，实际取回的单元照计', () async {
    for (final change in [
      {'quote': '字' * 447},
      {'chapter': 9},
      {'start': 14, 'end': 461},
      {'version': 'v99'},
      {'ref': 'e2'},
    ]) {
      final s = await folded(reload: (p) => {...p, ...change});
      await expectLater(s.window.recheck(s.scope, 2), refusal('evidenceGap'));
      expect(s.cost, {'attempts': 1, 'units': 447});
      expect(s.window.hidden(2), isTrue);
      await expectLater(s.step(), refusal('staleProjection'));
    }
  });

  test('按 UTF-16 在读取前核余额，次数未用尽也不能突破总单元上限', () async {
    var reads = 0;
    Json loader(Json pin) {
      reads++;
      return pin;
    }

    final one = await folded(length: 448, reload: loader);
    await expectLater(one.window.recheck(one.scope, 2), refusal('rereadLimit'));
    expect(reads, 0);
    expect(one.cost, {'attempts': 1, 'units': 0});
    final two = await folded(
      length: 448,
      limit: RereadLimit.eighty,
      reload: loader,
    );
    await two.window.recheck(two.scope, 2);
    await expectLater(two.window.recheck(two.scope, 3), refusal('rereadLimit'));
    expect(reads, 1);
    expect(two.cost, {'attempts': 2, 'units': 448});
  });

  test('核回开始后旧答复作废，核回中不能重入或派发，更正后晚到原文不得重现', () async {
    final gate = Completer<Json>(), inFlight = Completer<Json>();
    late Json pin;
    final s = await folded(
      limit: RereadLimit.eighty,
      reload: (p) {
        pin = p;
        return gate.future;
      },
    );
    final answer = s.step(script: (_) => inFlight.future, preview: false);
    final reread = s.window.recheck(s.scope, 2);
    inFlight.complete(cases.answer(['e1']));
    await expectLater(answer, refusal('staleProjection'));
    await expectLater(s.step(), refusal('busy'));
    await expectLater(s.window.recheck(s.scope, 3), refusal('busy'));
    s.append({'author': '范围更正'});
    gate.complete(pin);
    await expectLater(reread, refusal('staleProjection'));
    expect(s.window.hidden(2), isTrue);
    expect(s.cost, {'attempts': 2, 'units': 447});
  });

  test('最新决定取代在途结果，余额或时限变化后不能交付', () async {
    final s = cases.Session(trail().task);
    final gate = Completer<Json>();
    final old = s.step(script: (_) => gate.future);
    await s.step(preview: false);
    gate.complete(cases.answer());
    await expectLater(old, refusal('staleProjection'));
    final left = <String, dynamic>{
      'decisions': 1,
      'time': 1,
      'tools': 0,
      'readUnitsPerQuery': 4096,
    };
    await expectLater(
      s.step(remaining: left, response: cases.lookup('证人')),
      refusal('exhausted'),
    );
    await expectLater(
      s.step(
        remaining: left,
        script: (_) async {
          left['time'] = 0;
          return cases.answer();
        },
      ),
      refusal('staleProjection'),
    );
    final count = s.calls;
    await expectLater(s.step(remaining: left), refusal('exhausted'));
    expect(s.calls, count);
  });

  test('不允许越过视角、授权章数或查询上限，不接受伪造的目录位置或重复动作', () async {
    final t = trail(split: true);
    final s = cases.Session(t.task, split: true);
    final from = t.turns.first.event;
    final past = clone(from);
    past['observation']['scanned'].single['chapter'] = 100;
    expect(() => s.append(past), refusal('visibility'));
    final pov = cases.Session({...t.task, 'observer': '小禾'}, split: true);
    expect(() => pov.append(from), refusal('visibility'));
    s.append(from);
    expect(() => s.append(from), refusal('noProgress'));
    await expectLater(
      s.step(response: cases.lookup('🚣' * 65)),
      refusal('queryLimit'),
    );
    await expectLater(s.step(response: cases.lookup('🚣' * 64)), completes);
    final wider = clone(t.turns[1].event['decision']);
    wider['args']['end']++;
    await expectLater(s.step(response: wider), refusal('foreignLocation'));
    await expectLater(
      s.step(response: {'kind': 'replace', 'text': '改', 'refs': []}),
      refusal('unauthorizedAction'),
    );
  });

  test('不可压缩帧等于硬限可以发出，少一个单元阻断，不收下被拒绝的折叠结果', () async {
    final t = trail();
    final s = cases.Session(t.task);
    s.append(t.turns.first.event, protect: true);
    await s.step();
    final size = s.row['units'] as int;
    await s.step(cap: size);
    await expectLater(s.step(cap: size - 1), refusal('inputLimit'));
    expect(s.calls, 2);
    expect(s.row['folded'], 0);
    expect(s.window.hidden(1), isFalse);
  });

  test('短题报文逐字节一致，合成入口拒绝外部路径与执行参数', () async {
    for (final split in [false, true]) {
      final t = trail(split: split);
      for (var turns = 1; turns <= 5; turns++) {
        final old = await baseline.replay(
          t,
          turns: turns,
          cap: 16384,
          compress: true,
        );
        final r = await driver.runTrail(t, turns, 16384, RereadLimit.none);
        expect(r['result'], 'gap');
        expect(r['result'], old['result']);
        expect(r['last']['ranges'], isEmpty);
        expect(r['last']['wire'], old['last']['wire']);
        expect(r['total'], old['total']);
        expect(r['reread'], {'attempts': 0, 'units': 0, 'readUs': 0});
      }
    }
    await expectLater(driver.main(['live']), throwsFormatException);
    await expectLater(
      cases.main(['--library', 'other']),
      throwsFormatException,
    );
  });
}
