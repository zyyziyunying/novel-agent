import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:novel_agent/src/harness/ledger.dart' show Denied;
import 'package:novel_agent/src/harness/protocol.dart' show digest;
import 'package:novel_agent/src/openai_context.dart';
import 'package:novel_agent/src/openai_explicit.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import '../../tool/openai_l1.dart' as l1;

void action(Json raw, Json decision) {
  raw['output'].last['content'].single['text'] = jsonEncode({
    'decision': decision,
  });
}

void main() {
  late Directory dir;
  setUp(
    () => dir = (Directory(
      '.local',
    )..createSync()).createTempSync('free02-').absolute,
  );
  tearDown(() => dir.deleteSync(recursive: true));

  test('自主清单只开放 C，旧三组审批不能复用，模拟与正式题面一致', () {
    final p = l1.cachePlan('free');
    expect(p['batch'], 'openai-cache-sol-free-02');
    expect(p['order'], ['C']);
    expect(p['maxMicroUsd'], 276480);
    expect(p['connectionPolicy']['scope'], 'serial-per-run');
    expect(l1.cachePlan('free', mock: true), {
      ...p,
      'mode': 'mock',
      'batch': 'mock-cache-sol-free-02',
    });
    final old = jsonDecode(
      File(
        'docs/research/runs/2026-12-30-cache-fixed-04/free.json',
      ).readAsStringSync(),
    );
    final now = DateTime.utc(2026, 12, 31);
    expect(
      () => l1.checkCacheApproval(
        p,
        jsonEncode({
          'approve': l1.approvalId(old),
          'checkedUtc': now.toIso8601String(),
          'track': 'free',
          'counts': 9,
          'generations': 9,
          'maxMicroUsd': 276480,
          'ratesAndBalanceVerified': true,
          'freeCountVerified': true,
        }),
        now,
      ),
      throwsA(isA<Denied>()),
    );
  });

  test('主创直接回答只用一轮，不为双读者目标强制委派或伪造来源', () async {
    final r = await l1.rehearseCache(
      dir,
      'free',
      reply: (count, body, n) async {
        final raw = await l1.simulateCache(count, body, n);
        if (!count) {
          action(raw, {
            'answer': {'text': '两位读者都觉得有趣。', 'refs': [], 'uses': []},
          });
        }
        return raw;
      },
    );
    expect(r['complete'], true);
    expect(r['generations'], 1);
    expect(r['counts'], 1);
    expect(r['outcomes'].single['children'], 0);
    expect(r['assessment']['twoSourcedReports'], false);
    expect(r['assessment']['bothDispositions'], false);
    expect(r['cacheSummary']['C']['combined']['followups'], isNull);
  });

  test('两名初读者逆序完成，分区与引文不串线，断点只标主创稳定前缀', () async {
    final second = Completer<void>();
    final order = <int>[];
    final r = await l1.rehearseCache(
      dir,
      'free',
      reply: (count, body, n) async {
        final raw = await l1.simulateCache(count, body, n);
        if (count) return raw;
        final key = body['prompt_cache_key'] as String;
        if (key.contains('reader') && body['input'].length == 4) {
          final who = int.parse(key[key.length - 1]);
          if (who == 1) await second.future.timeout(const Duration(seconds: 5));
          order.add(who);
          if (who == 2) second.complete();
          action(raw, {
            'answer': {
              'text': '仅限当次报告的测试标记$who',
              'refs': ['e1'],
            },
          });
        }
        return raw;
      },
    );
    expect(r['complete'], true, reason: r['stopped']);
    expect(order, [2, 1]);
    expect(r['assessment']['sameReportText'], false);
    expect(r['assessment']['twoSourcedReports'], true);
    expect(r['assessment']['bothDispositions'], true);
    final file = File('${dir.path}/${r['batch']}.json');
    final data = jsonDecode(file.readAsStringSync())['data'];
    final rows = (data['attempts'] as List).cast<Json>();
    final groups = <String, List<Json>>{};
    for (final a in rows.where((a) => a['kind'] == 'generate')) {
      final b = Map<String, dynamic>.of(a['body']);
      final partition = b.remove('prompt_cache_key') as String;
      final lead = a['run'] == 'leader';
      final frames = groups.putIfAbsent(partition, () => []);
      if (frames.isNotEmpty) checkContinuation(frames.last, b);
      final input = simulationProjection(restoreEvents(b, count: false));
      final messages = b['input'] as List;
      expect(messages.last['content'], isA<String>());
      expect(
        messages.where((m) => m['content'] is List).length,
        lead ? [1, 2, 3, 4, 4][frames.length] : 0,
      );
      if (lead) {
        expect(input['remaining']['leaderDecisions'], 5 - frames.length);
        expect(
          input['remaining']['decisions'],
          9 -
              rows
                  .where((x) => x['kind'] == 'count')
                  .toList()
                  .indexWhere((x) => x['key'] == a['key']),
        );
      } else {
        expect(input['remaining']['decisions'], 2 - frames.length);
        expect(input['selection']['version'], 'visible');
        for (final marker in [
          '仅限当次报告的测试标记',
          '两位互相独立',
          'delegate_spawn',
          'leaderDecisions',
          'collaboration',
          'tool_skill',
          '/d1/',
          '/d2/',
        ]) {
          expect(jsonEncode(b), isNot(contains(marker)));
        }
      }
      frames.add(b);
    }
    expect(groups.values.map((v) => v.length), unorderedEquals([5, 2, 2]));
    for (final job in r['outcomes'].single['readers']) {
      final id = job['run'].split('/')[1].substring(1);
      expect(job['report']['text'], '仅限当次报告的测试标记$id');
    }
    final child = rows.firstWhere(
      (a) => a['kind'] == 'generate' && a['run'] != 'leader',
    );
    child['run'] = 'leader';
    file.writeAsStringSync(jsonEncode({'data': data, 'hash': digest(data)}));
    expect(() => l1.inspectCacheMock(dir, 'free'), throwsA(anything));
  });

  test('主创连续使用本地工具，五次后不再发第六次计数', () async {
    final r = await l1.rehearseCache(
      dir,
      'free',
      reply: (count, body, n) async {
        final raw = await l1.simulateCache(count, body, n);
        if (!count) {
          action(raw, {
            'tool_search': {'query': '测试$n'},
          });
        }
        return raw;
      },
    );
    expect(r['complete'], false);
    expect(r['counts'], 5, reason: r['stopped']);
    expect(r['generations'], 5);
    expect(r['stopped'], 'requestLimit');
    expect(r['heldMicroUsd'], 0);
  });

  test('主创模拟有读写、读者短输入无写入，各自首轮和续轮独立统计', () async {
    final r = await l1.rehearseCache(
      dir,
      'free',
      reply: (count, b, n) async {
        final raw = await l1.simulateCache(count, b, n);
        final lead = b['input'][1]['content'] is List;
        if (!lead) return raw;
        final step = (b['input'] as List).length - 3;
        final tokens = 1500 + 100 * step;
        if (count) {
          raw['input_tokens'] = tokens;
        } else {
          final u = raw['usage'];
          u['input_tokens'] = tokens;
          u['total_tokens'] = tokens + 100;
          u['input_tokens_details']['cached_tokens'] = step == 0
              ? 0
              : 1200 + 100 * step;
          u['input_tokens_details']['cache_write_tokens'] = step == 0
              ? 1300
              : step == 4
              ? 0
              : 100;
        }
        return raw;
      },
    );
    expect(r['complete'], true, reason: r['stopped']);
    final m = r['cacheSummary']['C'];
    expect(m['sessions']['leader']['followups']['cacheRead'], 5800);
    expect(m['sessions']['leader']['followups']['input'], 7000);
    expect(m['combined']['initial']['calls'], 3);
    expect(m['combined']['followups']['calls'], 6);
    expect(m['combined']['all']['input'], 10900);
    expect(m['combined']['all']['cacheRead'], 5800);
    expect(m['combined']['all']['cacheWrite'], 1600);
    expect(m['combined']['all']['netSavingTenthMicroUsd'], 102200);
    expect(m['combined']['all']['totalMicroUsd'], r['knownMicroUsd']);
  });

  for (final fail in ['cache', 'scope', 'timeout']) {
    test('读者 $fail 异常停止，已计费用不丢，逾时无补发', () async {
      final sent = <int>[];
      final r = await l1.rehearseCache(
        dir,
        'free',
        reply: (count, body, n) async {
          sent.add(n);
          final raw = await l1.simulateCache(count, body, n);
          if (!count && body['prompt_cache_key'].endsWith('reader-1')) {
            if (fail == 'cache') raw.remove('prompt_cache_options');
            if (fail == 'scope') action(raw, {'delegate_spawn': {}});
            if (fail == 'timeout') throw TimeoutException('HIDDEN_FAILURE');
          }
          return raw;
        },
      );
      expect(r['complete'], false);
      expect(
        r['stopped'],
        fail == 'cache'
            ? 'cacheMode'
            : fail == 'timeout'
            ? 'timeout'
            : isNotNull,
      );
      final child = (r['attempts'] as List).singleWhere(
        (a) => a['kind'] == 'generate' && a['run'] != 'leader',
      );
      expect(child['usage']?['microUsd'], fail == 'timeout' ? null : 2200);
      expect(
        r['heldMicroUsd'],
        greaterThanOrEqualTo(fail == 'timeout' ? 30720 : 0),
      );
      expect(r['assessment']['status'], 'incomplete');
      expect(jsonEncode(r), isNot(contains('HIDDEN_FAILURE')));
      expect(l1.inspectCacheMock(dir, 'free'), r);
      expect(() => l1.cacheReview(r), throwsA(isA<Denied>()));
      expect(sent, hasLength(r['attempts'].length));
    });
  }
}
