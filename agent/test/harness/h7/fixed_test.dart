import 'dart:async';
import 'dart:convert';

import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import '../../../tool/h7_fixed.dart' as fixed;

Future<Json> run({fixed.MockReceipt? alter, int Function()? clock}) =>
    fixed.rehearseFixed(fixed.frozenPlan(), alter: alter, clockMs: clock);

void main() {
  test('只允许 plan 和 mock，拒绝真实派发、第二批和额外参数', () async {
    for (final args in [
      ['execute'],
      ['free'],
      ['mock', 'execute'],
      <String>[],
    ]) {
      await expectLater(fixed.main(args), throwsA(isA<Denied>()));
    }
  });

  test('同题逐帧冻结，动态尾部无标记，换段后仍有原始证词', () async {
    final plan = await fixed.fixedPlan();
    expect(plan, fixed.frozenPlan());
    expect(plan['authorized'], false);
    final a = plan['arms'][0], b = plan['arms'][1];
    expect(a['partition'], isNot(b['partition']));
    for (var i = 0; i < 6; i++) {
      final full = a['frames'][i], fold = b['frames'][i];
      expect(full['segment'], 0);
      expect(fold['segment'], i < 4 ? 0 : 1);
      expect(
        fold['ranges'],
        i < 4
            ? []
            : [
                [2, 3],
              ],
      );
      expect(
        fold['marks'],
        i < 2
            ? [1, 2]
            : i < 4
            ? [1, 2, 4]
            : [1, 2, 5],
      );
      expect(full['generationSha256'], isNot(fold['generationSha256']));
      expect(full['countSha256'] == fold['countSha256'], i < 4);
      expect(full['generationUnits'], lessThanOrEqualTo(16384));
    }
    expect(
      b['frames'][5]['commonBytes'],
      greaterThan(b['frames'][4]['markedBytes']),
    );
  });

  test('拒绝变更上限、分区、顺序、摘要或授权位，模拟回执也不得开始', () async {
    for (final change in <void Function(Json)>[
      (p) => p['maxMicroUsd']++,
      (p) => p['inputPerCall']++,
      (p) => p['authorized'] = true,
      (p) => p['arms'][1]['partition'] = p['arms'][0]['partition'],
      (p) => p['arms'][0]['frames'][2]['generationSha256'] = 'other',
      (p) => p['arms'] = (p['arms'] as List).reversed.toList(),
      (p) => p['fixture']['source']['version'] = 'old',
    ]) {
      final p = fixed.frozenPlan();
      change(p);
      var calls = 0;
      await expectLater(
        fixed.rehearseFixed(
          p,
          alter: (i, r) async {
            calls++;
          },
        ),
        throwsA(isA<Denied>()),
      );
      expect(calls, 0);
    }
  });

  test('模拟两组六帧，计数后才生成，逐笔汇总，不外发', () async {
    final r = await run();
    expect(r['complete'], true);
    expect(r['manifest'], digest(fixed.frozenPlan()));
    expect(r['counts'], 12);
    expect(r['generations'], 12);
    expect(r['attempts'], hasLength(24));
    expect(r['networkRequests'], 0);
    expect(r['actualMicroUsd'], 0);
    expect(r['simulatedMicroUsd'], 17650);
    expect(r['heldMicroUsd'], 0);
  });

  test('无缓存读取且全部写入，含推理的满输出正好耗尽上限', () async {
    final r = await run(
      alter: (i, raw) async {
        if (i.isOdd) {
          raw['input_tokens'] = 16384;
        } else {
          raw['usage'] = {
            'input_tokens': 16384,
            'output_tokens': 2048,
            'total_tokens': 18432,
            'input_tokens_details': {
              'cached_tokens': 0,
              'cache_write_tokens': 16384,
            },
            'output_tokens_details': {'reasoning_tokens': 2047},
          };
        }
      },
    );
    expect(r['complete'], true);
    expect(r['simulatedMicroUsd'], 737280);
    expect(r['heldMicroUsd'], 0);
  });

  test('计数超限停止，不重新压缩或消耗生成预留', () async {
    final r = await run(
      alter: (i, raw) async {
        if (i == 13) raw['input_tokens'] = 16385;
      },
    );
    expect(r['stopped'], 'count');
    expect(r['counts'], 7);
    expect(r['generations'], 6);
    expect(r['heldMicroUsd'], 0);
  });

  test('计数之后篡改冻结清单，禁止生成', () async {
    final p = fixed.frozenPlan();
    final r = await fixed.rehearseFixed(
      p,
      alter: (i, raw) async {
        p['maxGenerations']++;
      },
    );
    expect(r['stopped'], 'manifest');
    expect(r['generations'], 0);
  });

  for (final (index, (reason, edit)) in <(String, void Function(Json))>[
    ('identity', (r) => r['id'] = 'resp_mock_1'),
    ('identity', (r) => r['model'] = 'unexpected'),
    ('usage', (r) => r['usage']['input_tokens'] = 601),
    ('usage', (r) => r['usage']['output_tokens'] = 2049),
    ('invalidReceipt', (r) => r.remove('usage')),
    ('timeout', (r) => throw TimeoutException('private')),
    ('invalidReceipt', (r) => throw StateError('private')),
  ].indexed) {
    test('生成结果未知时保留整笔，停止后续请求 $index $reason', () async {
      final r = await run(
        alter: (i, raw) async {
          if (i == 4) edit(raw);
        },
      );
      expect(r['stopped'], reason);
      expect(r['attempts'], hasLength(4));
      expect(r['heldMicroUsd'], 61440);
      expect(r['simulatedMicroUsd'], 2450);
      expect(jsonEncode(r), isNot(contains('private')));
    });
  }

  for (final (name, expected, edit) in <(String, String, void Function(Json))>[
    ('缺失显式回执', 'cacheMode', (r) => r.remove('prompt_cache_options')),
    ('时长错误', 'cacheMode', (r) => r['prompt_cache_options']['ttl'] = '12h'),
    ('预热', 'cacheMode', (r) => r['prompt_cache_options']['prewarm'] = true),
    (
      '缺失写量',
      'cacheWrites',
      (r) => r['usage']['input_tokens_details'].remove('cache_write_tokens'),
    ),
    (
      '写量明细冲突',
      'cacheWrites',
      (r) =>
          r['usage']['input_tokens_details']['cache_write_tokens_details']['ttl_12h_tokens'] =
              1,
    ),
    (
      '截断',
      'maxOutputTokens',
      (r) {
        r['status'] = 'incomplete';
        r['incomplete_details'] = {'reason': 'max_output_tokens'};
      },
    ),
    (
      '折叠后引用导航中的旧编号',
      'citation',
      (r) => r['output'][0]['content'][0]['text'] =
          '{"decision":{"answer":{"text":"旧引用","refs":["e2"]}}}',
    ),
    (
      '禁止改稿',
      'action',
      (r) => r['output'][0]['content'][0]['text'] =
          '{"decision":{"replace":{"text":"新稿","refs":["e1"]}}}',
    ),
  ]) {
    test('$name，已知或保守用量入账，停在 F1 第五帧', () async {
      final r = await run(
        alter: (i, raw) async {
          if (i == 22) edit(raw);
        },
      );
      expect(r['stopped'], expected);
      expect(r['attempts'], hasLength(22));
      expect(r['heldMicroUsd'], 0);
      expect(r['simulatedMicroUsd'], name == '缺失写量' ? 16400 : 16375);
    });
  }

  test('搜索提议不执行、不进入下一帧', () async {
    final r = await run(
      alter: (i, raw) async {
        if (i == 2) {
          raw['output'][0]['content'][0]['text'] =
              '{"decision":{"tool_search":{"query":"额外搜索"}}}';
        }
      },
    );
    expect(r['complete'], true);
    expect(r['attempts'][1]['proposal'], 'tool');
    expect(
      r['attempts'][2]['sha256'],
      fixed.frozenPlan()['arms'][0]['frames'][1]['countSha256'],
    );
    expect(jsonEncode(r), isNot(contains('额外搜索')));
  });

  test('到达超时边界、整批过期或时钟回退，不再推进', () async {
    for (final (at, ms, reason) in [
      (1, 15000, 'timeout'),
      (2, 45000, 'timeout'),
      (2, 780000, 'deadline'),
      (2, -1, 'clock'),
    ]) {
      var now = 0;
      final r = await run(
        clock: () => now,
        alter: (i, raw) async {
          if (i == at) now = ms;
        },
      );
      expect(r['stopped'], reason);
      expect(r['attempts'], hasLength(at));
      expect(r['heldMicroUsd'], at == 2 ? 61440 : 0);
    }
  });
}
