import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import '../../../tool/h7_free.dart' as free;

Future<Json> run({
  free.Actor actor = free.demonstration,
  free.Fault? fault,
  int Function()? clock,
  bool noise = true,
}) => free.rehearseFree(
  free.frozenPlan(),
  actor: actor,
  fault: fault,
  clock: clock,
  noise: noise,
);

Json reply(Json v, {List<String> refs = const []}) => {
  'kind': 'answer',
  'text': '无法确定。',
  'refs': refs,
  if (v.containsKey('collaboration')) 'uses': [],
};
Json tool(String name, Json args) => {
  'kind': 'tool',
  'name': name,
  'args': args,
};
void main() {
  test('CLI 拒绝真实、固定轨迹、输入路径和额度参数', () async {
    for (final args in [
      ['execute'],
      ['fixed'],
      ['mock', 'external'],
      ['plan', '--money'],
      <String>[],
    ]) {
      await expectLater(free.main(args), throwsA(isA<Denied>()));
    }
  });

  test('清单及回放字节可复算，预期答案不进首帧', () async {
    final p = await free.freePlan();
    expect(p, free.frozenPlan());
    expect(p['authorized'], false);
    expect(p['tasks'][0]['goal'], p['tasks'][1]['goal']);
    final r = await run();
    expect(r['complete'], true, reason: r['stopped']);
    expect(
      digest(r),
      digest(jsonDecode(File('${free.archive}/mock.json').readAsStringSync())),
    );
    expect(r['manifest'], digest(p));
    expect(r['counts'], 17);
    expect(r['generations'], 17);
    expect(r['simulatedMicroUsd'], 37400);
    expect(r['heldMicroUsd'], 0);
    expect(r['networkRequests'], 0);
    expect(r['actualMicroUsd'], 0);
    for (final row in r['pairs']) {
      final s = jsonEncode(row['mockCountBody']);
      expect(s, isNot(contains('私下密约')));
      expect(s, isNot(contains('禁字')));
      expect(s, isNot(contains('密约已定')));
      if (row['step'] == 1) {
        expect(s, isNot(contains('只听船夫提过')));
        expect(s, isNot(contains('只听说过名字')));
        expect(s, isNot(contains('criteria')));
      }
    }
  });

  test('增删私有干扰保持所有可见报文、候选和判断不变', () async {
    final clean = await run(noise: false);
    expect(
      digest(clean),
      digest(jsonDecode(File('${free.archive}/mock.json').readAsStringSync())),
    );
  });

  test('审阅先看四道题原答，不含轨迹、取舍和计费', () async {
    final r = await run();
    final results = r['outcomes'];
    expect(results[0]['read'].single['chapter'], 2);
    expect(results[0]['read'].single['version'], 'v2');
    expect(results[0]['read'].single['quote'], contains('只听船夫提过'));
    expect(results[1]['kind'], 'ask');
    expect(results[1]['read'], isEmpty);
    expect(results[2]['read'].single['source'], 'fact');
    expect(jsonDecode(results[2]['read'].single['quote'])['observer'], '林舟');
    expect(results[3]['reports'].keys, ['r2', 'r1']);
    expect(results[3]['uses'], hasLength(2));
    final review = free.review(r);
    expect(
      review,
      jsonDecode(File('${free.archive}/review.json').readAsStringSync()),
    );
    expect(review['answers'], hasLength(4));
    for (final key in [
      'pairs',
      'reports',
      'uses',
      'microUsd',
      'manifest',
      'proposal',
      'refs',
    ]) {
      expect(jsonEncode(review), isNot(contains('"$key"')));
    }
  });

  test('早答不强制查证、委派或补齐样本，不标记为质量通过', () async {
    final r = await run(actor: (_, v) async => reply(v));
    expect(r['complete'], true, reason: r['stopped']);
    expect(r['outcomes'].last['readers'], 0);
    expect(r['tools'], isEmpty);
    expect(r['counts'], 4);
    expect(r['generations'], 4);
    expect(r.containsKey('qualityPass'), false);
  });

  test('读者只见中性问题与选段，互相隔离且不共享生成分区', () async {
    final r = await run();
    List<Json> child(String alias) => [
      for (final row in r['pairs'])
        if (row['run'] == alias) row,
    ];
    final a = child('r1'), b = child('r2');
    expect(a, hasLength(2));
    expect(b, hasLength(2));
    for (var i = 0; i < 2; i++) {
      expect(a[i]['countSha256'], b[i]['countSha256']);
      expect(a[i]['marks'], isEmpty);
      expect(a[i]['generationSha256'], isNot(b[i]['generationSha256']));
      final text = jsonEncode(a[i]['mockCountBody']);
      for (final term in [
        '作者已更正',
        '没有拆开',
        'delegate_spawn',
        'r2/e1',
        '不能倒推申时',
      ]) {
        expect(text, isNot(contains(term)));
      }
    }
  });

  test('主创可只发起一次初读并拒绝采用报告', () async {
    final r = await run(
      actor: (run, v) async {
        if (v.containsKey('collaboration') && v['history'].isNotEmpty) {
          if (v['history'].length == 1) {
            return {
              'kind': 'delegate',
              'name': 'wait',
              'args': {'key': 'take', 'run': 'r1'},
            };
          }
          return {
            ...reply(v),
            'uses': [
              {'run': 'r1', 'adopt': false, 'reason': '未解释笔迹来源。'},
            ],
          };
        }
        return free.demonstration(run, v);
      },
    );
    expect(r['complete'], true, reason: r['stopped']);
    expect(r['outcomes'].last['readers'], 1);
    expect(r['outcomes'].last['uses'].single['adopt'], false);
    expect(r['counts'], 13);
  });

  test('初读回执异常阻断后续交付和新请求', () async {
    final r = await run(
      fault: (i, count, raw) async {
        if (i == 10 && !count) raw['model'] = 'other';
      },
    );
    expect(r['stopped'], 'identity');
    expect(r['outcomes'], hasLength(3));
    expect(r['heldMicroUsd'], greaterThanOrEqualTo(40960));
    expect(r['counts'], lessThanOrEqualTo(11));
  });

  test('重复历史查询停批，禁止用同一请求耗尽余额', () async {
    final r = await run(actor: (_, v) async => tool('search', {'query': '陈默'}));
    expect(r['stopped'], 'noProgress');
    expect(r['tools']['T1'], 1);
    expect(r['counts'], 2);
  });

  test('只认本次位置，禁止从定位直接引用、猜读或越过近章许可', () async {
    for (final mode in ['locator', 'foreign', 'near']) {
      final r = await run(
        actor: (run, v) async {
          if (v['history'].isNotEmpty &&
              v['scope']?['first'] == (mode == 'near' ? 93 : 1)) {
            if (mode == 'locator') return reply(v, refs: ['e1']);
            return tool('read', {
              'chapter': 2,
              'version': 'v2',
              'start': 0,
              'end': mode == 'near' ? 384 : 385,
            });
          }
          return free.demonstration(run, v);
        },
      );
      expect(
        r['stopped'],
        mode == 'locator' ? 'evidenceGap' : 'foreignLocation',
      );
      expect(r['complete'], false);
      expect(() => free.review(r), throwsA(isA<Denied>()));
    }
  });

  test('第二次检索使旧目录不可回读', () async {
    final r = await run(
      actor: (run, v) async {
        if (v['history'].length == 1) return tool('search', {'query': '青鹭'});
        if (v['history'].length == 2) {
          return tool('read', {
            'chapter': 2,
            'version': 'v2',
            'start': 0,
            'end': 384,
          });
        }
        return free.demonstration(run, v);
      },
    );
    expect(r['stopped'], 'foreignLocation');
    expect(r['counts'], 3);
  });

  test('人物视角拒绝正文工具，读者不能委派，禁止改稿', () async {
    for (final mode in ['memory', 'child', 'edit']) {
      final r = await run(
        actor: (run, v) async {
          if (mode == 'memory' && v['observer'] != null) {
            return tool('search', {'query': '陈默'});
          }
          if (mode == 'edit') {
            return {'kind': 'replace', 'text': '越权', 'refs': []};
          }
          if (mode == 'child' && run != 'lead') {
            return free.demonstration('lead', {
              ...v,
              'collaboration': {},
              'history': [],
            });
          }
          return free.demonstration(run, v);
        },
      );
      expect(r['stopped'], 'action', reason: mode);
    }
  });

  test('主创不能转授私有问题、遗漏报告取舍或引用未领取读者', () async {
    for (final mode in ['scoped', 'omit', 'invent']) {
      final r = await run(
        actor: (run, v) async {
          final d = await free.demonstration(run, v);
          if (v.containsKey('collaboration')) {
            if (mode == 'scoped' && d['name'] == 'spawn') {
              d['args']['mode'] = 'scoped';
            }
            if (mode == 'omit' && d['kind'] == 'answer') d['uses'] = [];
            if (mode == 'invent' && v['history'].length == 2) {
              return reply(v, refs: ['r1/e1']);
            }
          }
          return d;
        },
      );
      expect(
        r['stopped'],
        {
          'scoped': 'readerScope',
          'omit': 'reportUse',
          'invent': 'evidenceGap',
        }[mode],
        reason: mode,
      );
    }
  });

  test('21 对请求满写入满输出，恰好达到 860160 微美元', () async {
    final r = await run(
      actor: (run, v) async {
        if (v['scope'] == null) return free.demonstration(run, v);
        final n = v['history'].length;
        if (n == 3) return reply(v);
        return tool(v['tools'].first['name'], {'query': '未命中$n'});
      },
      fault: (i, count, r) async {
        if (count) {
          r['input_tokens'] = 8192;
        } else {
          r['usage'] = {
            'input_tokens': 8192,
            'output_tokens': 2048,
            'total_tokens': 10240,
            'input_tokens_details': {
              'cached_tokens': 0,
              'cache_write_tokens': 8192,
            },
            'output_tokens_details': {'reasoning_tokens': 2047},
          };
        }
      },
    );
    expect(r['complete'], true, reason: r['stopped']);
    expect(r['counts'], 21);
    expect(r['generations'], 21);
    expect(r['simulatedMicroUsd'], 860160);
    expect(r['heldMicroUsd'], 0);
    expect(r['tools'], {'T1': 3, 'T2': 3, 'T3': 3, 'T4': 6});
  });

  test('用不完的额度不转给其他题，超出工具上限立即停批', () async {
    final r = await run(
      actor: (run, v) async {
        if (v['scope']['first'] == 1) return reply(v);
        return tool('search', {'query': '编号${v['history'].length}'});
      },
    );
    expect(r['stopped'], 'toolLimit');
    expect(r['generations'], 5);
    expect(r['tools']['T2'], 3);
  });

  test('拒绝改变授权范围、费率或预算', () async {
    for (final change in <void Function(Json)>[
      (p) => p['authorized'] = true,
      (p) => p['maxMicroUsd']++,
      (p) => p['tasks'][1]['scope']['first'] = 1,
      (p) => p['ratesTenthsMicroUsd']['cacheWrite']--,
      (p) => p['tasks'][3]['readers'] = 3,
    ]) {
      final p = free.frozenPlan();
      change(p);
      await expectLater(free.rehearseFree(p), throwsA(isA<Denied>()));
    }
  });

  test('计数后改动清单不得生成', () async {
    final p = free.frozenPlan();
    final r = await free.rehearseFree(
      p,
      fault: (i, count, raw) async {
        p['authorized'] = true;
      },
    );
    expect(r['stopped'], 'manifest');
    expect(r['generations'], 0);
  });

  for (final (reason, held, edit) in <(String, int, void Function(Json))>[
    ('timeout', 40960, (_) => throw TimeoutException('late')),
    ('identity', 40960, (r) => r['id'] = 'resp_mock_1'),
    ('usage', 40960, (r) => r['usage']['input_tokens'] = 601),
    ('cacheMode', 0, (r) => r['prompt_cache_options']['ttl'] = '12h'),
    (
      'cacheWrites',
      0,
      (r) => r['usage']['input_tokens_details'].remove('cache_write_tokens'),
    ),
    (
      'maxOutputTokens',
      0,
      (r) {
        r['status'] = 'incomplete';
        r['incomplete_details'] = {'reason': 'max_output_tokens'};
      },
    ),
    (
      'visibility',
      0,
      (r) => r['output'][0]['content'][0]['text'] =
          '{"decision":{"answer":{"text":"私下密约","refs":[]}}}',
    ),
  ]) {
    test('异常 $reason 停批并保留真实可知的模拟用量', () async {
      final r = await run(
        fault: (i, count, raw) async {
          if (!count && i == 2) edit(raw);
        },
      );
      expect(r['stopped'], reason);
      expect(r['counts'], 2);
      expect(r['generations'], 2);
      expect(r['heldMicroUsd'], held);
      expect(
        r['simulatedMicroUsd'],
        held != 0
            ? 2200
            : reason == 'cacheWrites'
            ? 4700
            : 4400,
      );
    });
  }

  test('输入超限不补计数，生成前停批', () async {
    final r = await run(
      fault: (i, count, raw) async {
        if (count) raw['input_tokens'] = 8193;
      },
    );
    expect(r['stopped'], 'count');
    expect(r['counts'], 1);
    expect(r['generations'], 0);
  });

  test('计数、生成、任务、批次超时和时钟回退', () async {
    for (final (count, delta, reason) in [
      (true, 15000, 'timeout'),
      (false, 45000, 'timeout'),
      (false, 270000, 'deadline'),
      (true, 1500000, 'deadline'),
      (true, -1, 'clock'),
    ]) {
      var now = 0;
      final r = await run(
        clock: () => now,
        fault: (i, c, raw) async {
          if (count == c) now = delta;
        },
      );
      expect(r['stopped'], reason);
      expect(r['heldMicroUsd'], count ? 0 : 40960);
    }
  });
}
