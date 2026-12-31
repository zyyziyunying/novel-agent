import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:novel_agent/novel_agent.dart' show HistoryQuery;
import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import '../../../tool/h7_free_live.dart' as live;
import '../../../tool/h7_free.dart' as offline;

Future<Json> receipt(
  bool count,
  Json body,
  int i,
  String run,
  Json view, {
  Json? action,
}) async {
  if (count) return {'object': 'response.input_tokens', 'input_tokens': 8192};
  final d = action ?? await offline.demonstration(run, view);
  final tag = d['name'] == null ? d['kind'] : '${d["kind"]}_${d["name"]}';
  final args = d['args'] ?? (Map.of(d)..remove('kind'));
  return {
    'object': 'response',
    'id': 'resp_test_$i',
    'model': 'gpt-6.2-sol',
    'store': false,
    'reasoning': {'effort': 'high'},
    'tools': [],
    'service_tier': 'default',
    'status': 'completed',
    'prompt_cache_options': <String, dynamic>{'mode': 'explicit', 'ttl': '30m'},
    'usage': <String, dynamic>{
      'input_tokens': 8192,
      'output_tokens': 2048,
      'total_tokens': 10240,
      'input_tokens_details': {'cached_tokens': 0, 'cache_write_tokens': 8192},
      'output_tokens_details': {'reasoning_tokens': 100},
    },
    'output': [
      {
        'role': 'assistant',
        'status': 'completed',
        'type': 'message',
        'content': [
          {
            'type': 'output_text',
            'text': jsonEncode({
              'decision': {tag: args},
            }),
          },
        ],
      },
    ],
  };
}

void main() {
  late Directory dir;
  setUp(() {
    dir = Directory('.local').createTempSync('h7-live-test-');
  });
  test('授权绑定当前源码、时效、金额和计数上限', () {
    final now = DateTime.utc(2026, 12, 31);
    final p = <String, dynamic>{
      'batch': 'openai-h7-free-01',
      'approve': live.manifest,
      'checkedUtc': now.toIso8601String(),
      'runnerSha256': sha256
          .convert(File('agent/tool/h7_free_live.dart').readAsBytesSync())
          .toString(),
      'counts': 21,
      'generations': 21,
      'maxMicroUsd': 860160,
      'verified': [
        'model',
        'rates',
        'freeCount',
        'noExtras',
        'balance',
        'monthlyLimit',
      ],
    };
    live.validateApproval(p, now);
    for (final key in p.keys) {
      expect(
        () => live.validateApproval({...p, key: 'x'}, now),
        throwsA(anything),
      );
    }
    for (final sec in [-1, 600]) {
      expect(
        () => live.validateApproval(p, now.add(Duration(seconds: sec))),
        throwsA(isA<Denied>()),
      );
    }
  });
  test('冻结模拟逐轮相符，每次先写账后发送，单次认领', () async {
    final mock = jsonDecode(
      File('${offline.archive}/mock.json').readAsStringSync(),
    );
    final r = await live.simulate(dir, (count, body, i, run, view) async {
      final saved = jsonDecode(
        File('${dir.path}/mock.json').readAsStringSync(),
      )['data'];
      final row = mock['pairs'].singleWhere(
        (x) =>
            x['id'] == saved['pairs'][i - 1]['id'] &&
            x['run'] == run &&
            x['step'] == saved['pairs'][i - 1]['step'],
      );
      if (saved['attempts'].last['state'] != 'pending' ||
          !count && saved['held'] < 40960 ||
          sha256.convert(utf8.encode(jsonEncode(body))).toString() !=
              row[count ? 'countSha256' : 'generationSha256']) {
        throw const Denied('wire');
      }
      return receipt(count, body, i, run, view);
    });
    expect(r['complete'], true, reason: r['stopped']);
    expect(r['spent'], 17 * 40960);
    expect(r['held'], 0);
    expect(r['attempts'], hasLength(34));
    expect(r['outcomes'], mock['outcomes']);
    await expectLater(live.simulate(dir, receipt), throwsA(isA<Denied>()));
  });
  test('孤立认领锁阻止再次派发', () async {
    File('${dir.path}/mock.lock').createSync(exclusive: true);
    await expectLater(
      live.simulate(dir, receipt),
      throwsA(isA<FileSystemException>()),
    );
  });
  test('实际时钟下各题用满，21 次封顶', () async {
    final r = await live.simulate(dir, (c, b, i, run, v) async {
      final n = v['history'].length;
      return receipt(
        c,
        b,
        i,
        run,
        v,
        action: v['scope'] == null
            ? null
            : n == 3
            ? {'kind': 'answer', 'text': '无法判断', 'refs': []}
            : {
                'kind': 'tool',
                'name': v['tools'].first['name'],
                'args': {'query': '未命中$n'},
              },
      );
    }, realClock: true);
    expect(r['complete'], true, reason: r['stopped']);
    expect(r['counts'], 21);
    expect(r['generations'], 21);
    expect(r['spent'], 860160);
    expect(r['held'], 0);
  });
  for (final (reason, held, spent, edit)
      in <(String, int, int, void Function(Json))>[
        ('count', 0, 0, (v) => v['input_tokens'] = 8193),
        ('timeout', 40960, 0, (_) => throw TimeoutException('pending')),
        ('identity', 40960, 0, (v) => v['model'] = 'wrong'),
        ('usage', 40960, 0, (v) => v['usage']['input_tokens'] = 1),
        (
          'cacheMode',
          0,
          40960,
          (v) => v['prompt_cache_options']['ttl'] = '12h',
        ),
        (
          'maxOutputTokens',
          0,
          40960,
          (v) {
            v['status'] = 'incomplete';
            v['incomplete_details'] = {'reason': 'max_output_tokens'};
          },
        ),
        (
          'evidenceGap',
          0,
          40960,
          (v) => v['output'][0]['content'][0]['text'] =
              '{"decision":{"answer":{"text":"声称已读","refs":["e1"]}}}',
        ),
      ]) {
    test('首次异常 $reason 后停批并核账', () async {
      final r = await live.simulate(dir, (c, b, i, run, v) async {
        final raw = jsonDecode(jsonEncode(await receipt(c, b, i, run, v)));
        if (c == (reason == 'count')) edit(raw);
        return raw;
      });
      expect(r['stopped'], reason);
      expect(r['held'], held);
      expect(r['spent'], spent);
      expect(r['counts'], 1);
      expect(r['generations'], reason == 'count' ? 0 : 1);
    });
  }
  test('读者异常与主创在途重叠，迟到可信用量照计，不能推进', () async {
    final started = Completer<void>();
    final r = await live.simulate(dir, (c, b, i, run, v) async {
      final raw = await receipt(c, b, i, run, v);
      if (!c && i == 10) {
        await started.future.timeout(const Duration(seconds: 3));
        raw['model'] = 'wrong';
      }
      if (!c && i == 11) {
        started.complete();
        await Future<void>.delayed(const Duration(milliseconds: 60));
      }
      return raw;
    });
    expect(r['stopped'], 'identity');
    expect(r['counts'], 11);
    expect(r['generations'], 11);
    expect(r['held'], 40960);
    expect(r['spent'], 409600);
    expect(r['outcomes'], hasLength(3));
    expect(r['pairs'].last['state'], 'metered');
  });

  test('只读重放第二批七份实际决定，核对字面未命中与记忆查询上限', () async {
    final data = jsonDecode(
      File('${offline.archive}-results/receipts.json').readAsStringSync(),
    );
    final List pairs = data['pairs'];
    var cursor = 0;
    final replay = await offline.rehearseFree(
      offline.frozenPlan(),
      actor: (run, view) async {
        final row = pairs[cursor++];
        return row['decision'] as Json;
      },
    );
    expect(cursor, 7);
    expect(replay['outcomes'], data['outcomes']);
    expect(replay['stopped'], 'invalid');
    expect(replay['counts'], 7);
    expect(replay['generations'], 7);
    final String q = pairs.last['decision']['args']['query'];
    expect(q.length, 141);
    expect(() => HistoryQuery(q), throwsFormatException);
    expect(HistoryQuery('字' * 128).text.length, 128);
    expect(() => HistoryQuery('字' * 129), throwsFormatException);
    // Local control: identical scope, one literal term, then stop.
    final control = await offline.rehearseFree(
      offline.frozenPlan(),
      actor: (run, v) async {
        final scope = v['scope'];
        if (scope != null && v['history'].isEmpty) {
          return {
            'kind': 'tool',
            'name': v['tools'].first['name'],
            'args': {'query': '陈默'},
          };
        }
        return {'kind': 'stop', 'text': '仅核对合成目录'};
      },
    );
    expect(control['complete'], true, reason: control['stopped']);
    expect(
      [
        for (final o in control['outcomes'].take(3))
          o['lookups'].single['count'],
      ],
      [5, 0, 1],
    );
  });
}
