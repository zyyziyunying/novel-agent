import 'dart:convert';
import 'dart:io';

import 'package:novel_agent/src/harness/protocol.dart' show digest;
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import '../../tool/openai_l1.dart' as l1;

const marker = 'REDACT_THIS_RECEIPT';
typedef Edit = void Function(Json response);

Future<Json> trial(Directory dir, String arm, Edit edit) async {
  final r = await l1.rehearseCache(
    dir,
    'abc',
    reply: (count, body, n) async {
      // Decode like HttpClient so malformed provider field types can be
      // injected without a type error in the strongly typed local fixture.
      final raw =
          jsonDecode(jsonEncode(await l1.simulateCache(count, body, n)))
              as Json;
      if (!count && body['prompt_cache_key'].contains('-$arm-')) {
        edit(raw);
      }
      return raw;
    },
  );
  expect(l1.inspectCacheMock(dir, 'abc'), r);
  expect(jsonEncode(r).contains(marker), false);
  return r;
}

void main() {
  late Directory dir;
  setUp(
    () => dir = (Directory(
      '.local',
    )..createSync()).createTempSync('cache-receipt-').absolute,
  );
  tearDown(() {
    for (final f in dir.listSync().whereType<File>()) {
      expect(f.readAsStringSync().contains(marker), false);
    }
  });

  test('回环重放 02 A1 用量，合成缺省配置仍可完成 15 帧，未伪造平台确认', () async {
    final historical = jsonDecode(
      File(
        'docs/research/runs/2026-12-30-cache-fixed-02-results/receipts.json',
      ).readAsStringSync(),
    )['arms']['A']['calls'].single;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var ordinal = 0;
    server.listen((req) async {
      final body = jsonDecode(await utf8.decoder.bind(req).join()) as Json;
      final count = req.uri.path.endsWith('input_tokens');
      final raw = await l1.simulateCache(count, body, ++ordinal);
      if (ordinal == 1) {
        raw['input_tokens'] = historical['input'];
      } else if (ordinal == 2) {
        raw.remove('prompt_cache_options');
        raw['usage'] = {
          'input_tokens': historical['input'],
          'output_tokens': historical['output'],
          'total_tokens': historical['input'] + historical['output'],
          'input_tokens_details': {
            'cached_tokens': historical['read'],
            'cache_write_tokens': historical['write'],
            'cache_write_tokens_details': {
              'ttl_30m_tokens': historical['write'],
              'ttl_12h_tokens': 0,
            },
          },
          'output_tokens_details': {
            'reasoning_tokens': historical['reasoning'],
          },
        };
      } else if (!count && !body.containsKey('prompt_cache_options')) {
        raw['prompt_cache_options'] = null;
      }
      req.response.write(jsonEncode(raw));
      await req.response.close();
    });
    try {
      final r = await l1.rehearseCache(dir, 'abc', port: server.port);
      expect(r['complete'], true, reason: r['stopped']);
      expect(ordinal, 30);
      final first = r['attempts'][1];
      expect(first['cacheEvidence'], {
        'options': 'absent',
        'writeDetails': 'matched',
      });
      expect(first['cacheVerdict'], 'requestDefault');
      expect(first.containsKey('cacheMode'), false);
      expect(first['usage']['microUsd'], historical['microUsd']);
      expect(r['cacheSummary']['B']['cacheVerdicts'], {'requestDefault': 5});
      expect(r['cacheSummary']['C']['cacheVerdicts'], {'confirmed': 5});
      expect(l1.inspectCacheMock(dir, 'abc'), r);
    } finally {
      await server.close(force: true);
    }
  });

  test('同轨模拟 A/B 缺省与回显分列，C 每帧显式确认', () async {
    final r = await l1.rehearseCache(dir, 'abc');
    expect(r['complete'], true);
    final rows = (r['attempts'] as List).where((e) => e['kind'] == 'generate');
    expect(rows, hasLength(15));
    for (final arm in ['A', 'B', 'C']) {
      final group = rows.where((e) => e['arm'] == arm);
      expect(group, hasLength(5));
      final totals = r['cacheSummary'][arm]['cacheVerdicts'];
      if (arm == 'C') {
        expect(totals, {'confirmed': 5});
        expect(group.every((j) => j['cacheMode'] == 'explicit'), true);
      } else {
        expect(group.map((j) => j['cacheEvidence']['options']).toSet(), {
          'object',
          'absent',
          'null',
        });
        expect(totals['confirmed'] + totals['requestDefault'], 5);
        for (final row in group) {
          if (row['cacheEvidence']['options'] == 'object') {
            expect(row['cacheMode'], 'implicit');
          } else {
            expect(row['cacheVerdict'], 'requestDefault');
            expect(row.containsKey('cacheMode'), false);
          }
        }
      }
    }
  });

  test('默认模式的计费仍按已报告缓存读写而非全额输入价', () async {
    final r = await trial(dir, 'B', (j) {
      j.remove('prompt_cache_options');
      j['usage']['input_tokens_details'] = {
        'cached_tokens': 200,
        'cache_write_tokens': 100,
        'cache_write_tokens_details': {
          'ttl_30m_tokens': 100,
          'ttl_12h_tokens': 0,
        },
      };
    });
    expect(r['complete'], true);
    final b = r['cacheSummary']['B'];
    expect(b['cacheVerdicts'], {'requestDefault': 5});
    final all = b['combined']['all'];
    expect(all['cacheRead'], 1000);
    expect(all['cacheWrite'], 500);
    expect(all['totalMicroUsd'], 5 * 1870);
    expect(all['netSavingTenthMicroUsd'], 16500);
  });

  final cases = <(String, String, String, Edit)>[
    (
      'A',
      'malformedOptions',
      'invalidType',
      (j) => j['prompt_cache_options'] = marker,
    ),
    (
      'A',
      'modeMismatch',
      'absent',
      (j) => j['prompt_cache_options'].remove('mode'),
    ),
    (
      'A',
      'modeMismatch',
      'null',
      (j) => j['prompt_cache_options']['mode'] = null,
    ),
    (
      'A',
      'modeMismatch',
      'invalidType',
      (j) => j['prompt_cache_options']['mode'] = [marker],
    ),
    (
      'A',
      'modeMismatch',
      'other',
      (j) => j['prompt_cache_options']['mode'] = marker,
    ),
    (
      'A',
      'ttlMismatch',
      'absent',
      (j) => j['prompt_cache_options'].remove('ttl'),
    ),
    (
      'A',
      'ttlMismatch',
      'other',
      (j) => j['prompt_cache_options']['ttl'] = marker,
    ),
    (
      'A',
      'comparison',
      'present',
      (j) => j['prompt_cache_options']['comparison_response_id'] = marker,
    ),
    (
      'A',
      'prewarm',
      'invalidType',
      (j) => j['prompt_cache_options']['prewarm'] = marker,
    ),
    ('A', 'prewarm', 'on', (j) => j['prompt_cache_options']['prewarm'] = true),
    (
      'B',
      'modeMismatch',
      'explicit',
      (j) => j['prompt_cache_options']['mode'] = 'explicit',
    ),
    (
      'B',
      'ttlMismatch',
      '12h',
      (j) => j['prompt_cache_options']['ttl'] = '12h',
    ),
    (
      'C',
      'explicitRequired',
      'absent',
      (j) => j.remove('prompt_cache_options'),
    ),
    ('C', 'explicitRequired', 'null', (j) => j['prompt_cache_options'] = null),
    (
      'C',
      'modeMismatch',
      'implicit',
      (j) => j['prompt_cache_options']['mode'] = 'implicit',
    ),
    (
      'C',
      'ttlMismatch',
      'absent',
      (j) => j['prompt_cache_options'].remove('ttl'),
    ),
    (
      'C',
      'ttlMismatch',
      '12h',
      (j) => j['prompt_cache_options']['ttl'] = '12h',
    ),
    (
      'C',
      'comparison',
      'present',
      (j) => j['prompt_cache_options']['comparison_response_id'] = marker,
    ),
    ('C', 'prewarm', 'on', (j) => j['prompt_cache_options']['prewarm'] = true),
  ];
  for (final (arm, reason, label, edit) in cases) {
    test('$arm $reason $label 脱敏拒绝并保留已核实费用', () async {
      final r = await trial(dir, arm, edit);
      final row = r['attempts'].last;
      final calls = {'A': 1, 'B': 6, 'C': 11}[arm]!;
      expect(r['complete'], false);
      expect(r['generations'], calls);
      expect(r['counts'], calls);
      expect(r['knownMicroUsd'], calls * 2200);
      expect(r['heldMicroUsd'], 0);
      expect(r['stopped'], 'cacheMode');
      expect(row['cacheVerdict'], reason);
      expect(row['cacheEvidence'].values, contains(label));
      expect(row.containsKey('cacheMode'), false);
      expect(row['transport']['phase'], 'validatingCache');
      expect(row['transport']['fault'], 'rejected');
    });
  }

  for (final (reason, detail) in <(String, Object)>[
    ('invalidType', marker),
    ('longWrite', {'ttl_12h_tokens': 1, 'ttl_30m_tokens': 0}),
    ('malformed', {'ttl_12h_tokens': 0, 'ttl_30m_tokens': 0.0}),
    ('mismatch', {'ttl_12h_tokens': 0, 'ttl_30m_tokens': 1}),
  ]) {
    test('配置缺省时仍拒绝异常写入明细 $reason', () async {
      final r = await trial(dir, 'A', (j) {
        j.remove('prompt_cache_options');
        j['usage']['input_tokens_details']['cache_write_tokens_details'] =
            detail;
      });
      expect(r['stopped'], 'cacheTtl');
      expect(r['attempts'].last['cacheEvidence']['writeDetails'], reason);
      expect(r['knownMicroUsd'], 2200);
    });
  }
  test('缺省配置和写量时保守估费，严禁继续', () async {
    final r = await trial(dir, 'A', (j) {
      j.remove('prompt_cache_options');
      j['usage']['input_tokens_details'].remove('cache_write_tokens');
    });
    expect(r['stopped'], 'missingWrites');
    expect(r['attempts'].last['cacheVerdict'], 'missingWrites');
    expect(r['knownMicroUsd'], 2500);
    expect(
      r['cacheSummary']['A']['combined']['all']['netSavingTenthMicroUsd'],
      isNull,
    );
  });
  test('读账再次校验字段、来源、结论和模板，不能伪造确认或放宽 C', () async {
    final r = await l1.rehearseCache(dir, 'abc');
    final f = File("${dir.path}/${r['batch']}.json");
    final saved = f.readAsStringSync();
    for (final edit in <void Function(List)>[
      (a) => a[1]['cacheMode'] = 'implicit',
      (a) => a[1]['cacheVerdict'] = 'confirmed',
      (a) => a[1]['cacheEvidence']['unknown'] = 'unexpected',
      (a) => a[1].remove('cacheEvidence'),
      (a) => a.last['cacheEvidence']['mode'] = 'implicit',
      (a) => a.last['cacheEvidence']['prewarm'] = 'on',
      (a) {
        a.last.remove('cacheMode');
        a.last['cacheEvidence'] = {
          'options': 'absent',
          'writeDetails': 'absent',
        };
        a.last['cacheVerdict'] = 'requestDefault';
      },
    ]) {
      final data = jsonDecode(saved)['data'];
      edit(data['attempts']);
      f.writeAsStringSync(jsonEncode({'data': data, 'hash': digest(data)}));
      expect(() => l1.inspectCacheMock(dir, 'abc'), throwsA(anything));
    }
  });
}
