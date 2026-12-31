import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import '../../../tool/h7_fixed_live.dart' as live;
import '../../../tool/h7_fixed.dart' as offline;

Future<Json> receipt(bool count, Json body, int i) async {
  if (count) return {'object': 'response.input_tokens', 'input_tokens': 16384};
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
      'input_tokens': 16384,
      'output_tokens': 2048,
      'total_tokens': 18432,
      'input_tokens_details': {'cached_tokens': 0, 'cache_write_tokens': 16384},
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
            'text': '{"decision":{"answer":{"text":"听说","refs":["e1"]}}}',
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
      'batch': live.batch,
      'approve': live.manifest,
      'checkedUtc': now.toIso8601String(),
      'runnerSha256': sha256
          .convert(File('agent/tool/h7_fixed_live.dart').readAsBytesSync())
          .toString(),
      'counts': 12,
      'generations': 12,
      'maxMicroUsd': 737280,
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
  test('逐笔核对报文和派发前持久预留，满额完成后不可再次认领', () async {
    final p = offline.frozenPlan();
    final r = await live.simulate(dir, (count, body, i) async {
      final index = (i - 1) ~/ 2;
      final arm = p['arms'][index ~/ 6];
      final f = arm['frames'][index % 6];
      final saved = jsonDecode(
        File('${dir.path}/mock.json').readAsStringSync(),
      )['data'];
      if (saved['held'] != (count ? 0 : 61440) ||
          saved['attempts'].last['state'] != 'pending' ||
          body['prompt_cache_key'] != (count ? null : arm['partition']) ||
          sha256.convert(utf8.encode(jsonEncode(body))).toString() !=
              f[count ? 'countSha256' : 'generationSha256']) {
        throw const Denied('wire');
      }
      return receipt(count, body, i);
    });
    expect(r['complete'], true, reason: r['stopped']);
    expect(r['spent'], 737280);
    expect(r['held'], 0);
    expect(r['attempts'], hasLength(24));
    await expectLater(live.simulate(dir, receipt), throwsA(isA<Denied>()));
  });
  test('只剩认领锁时禁止重开', () async {
    File('${dir.path}/mock.lock').createSync(exclusive: true);
    await expectLater(
      live.simulate(dir, receipt),
      throwsA(isA<FileSystemException>()),
    );
  });
  for (final (reason, at, held, spent, edit)
      in <(String, int, int, int, void Function(Json))>[
        ('count', 1, 0, 0, (r) => r['input_tokens'] = 16385),
        ('timeout', 2, 61440, 0, (r) => throw TimeoutException('unknown')),
        ('identity', 4, 61440, 61440, (r) => r['id'] = 'resp_test_2'),
        ('usage', 2, 61440, 0, (r) => r['usage']['input_tokens'] = 1),
        (
          'cacheMode',
          2,
          0,
          61440,
          (r) => r['prompt_cache_options']['ttl'] = '12h',
        ),
        (
          'cacheWrites',
          2,
          0,
          61440,
          (r) =>
              r['usage']['input_tokens_details'].remove('cache_write_tokens'),
        ),
        ('incomplete', 2, 0, 61440, (r) => r['status'] = 'incomplete'),
        (
          'citation',
          22,
          0,
          675840,
          (r) => r['output'][0]['content'][0]['text'] =
              '{"decision":{"answer":{"text":"旧引用","refs":["e2"]}}}',
        ),
      ]) {
    test('异常即停并对账 $reason', () async {
      final result = await live.simulate(dir, (count, body, i) async {
        final raw = await receipt(count, body, i);
        if (i == at) edit(raw);
        return raw;
      });
      expect(result['stopped'], reason);
      expect(result['attempts'], hasLength(at));
      expect(result['held'], held);
      expect(result['spent'], spent);
      expect(result['complete'], false);
    });
  }
}
