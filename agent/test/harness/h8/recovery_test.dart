import 'dart:convert';
import 'dart:io';

import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import '../../s8_acceptance_test.dart' show fixture;

const _archive = 'docs/research/runs/2026-12-31-h84';
const _runner = 'agent/tool/h84.py';

Future<ProcessResult> _python(String script, List<String> args) => Process.run(
  'python3',
  ['-B', script, ...args],
  workingDirectory: fixture('agent').absolute.parent.path,
);

Future<List<Json>> _run(String mode, String name) async {
  final result = await _python(_runner, [mode]);
  expect(result.exitCode, 0, reason: result.stderr.toString());
  final records = const LineSplitter().convert(result.stdout as String);
  final expected = fixture('$_archive/$name.jsonl').readAsLinesSync();
  expect(records.length, expected.length);
  final rows = <Json>[];
  for (final (index, line) in records.indexed) {
    final Json row = jsonDecode(line);
    expect(row, jsonDecode(expected[index]), reason: '$mode row $index');
    rows.add(row);
  }
  return rows;
}

void main() {
  test('H8.4 只接受固定离线命令，不接收作品路径或真实派发参数', () async {
    for (final args in [
      ['live'],
      ['cases', '--library', 'external'],
      ['crash', '--endpoint'],
    ]) {
      final result = await _python(_runner, args);
      expect(result.exitCode, isNot(0));
      expect(result.stderr, contains('offline only'));
      expect(result.stdout, isEmpty);
    }
  });
  test('三份归档按原始题面与账本独立复算，拒绝同步篡改', () async {
    for (final check in ['verify', 'check_tampering']) {
      final result = await _python('$_archive/$check.py', []);
      expect(result.exitCode, 0, reason: result.stderr.toString());
      expect(result.stdout, contains('PASS'));
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('重跑会话、目标与费用边界，重开与在途更正均不返还占额', () async {
    final records = await _run('limits', 'limits');
    final probes = {for (final row in records) row['case']: row};
    expect(probes, hasLength(10));
    expect(probes['closed']!['activeMs'], 180000);
    expect(probes['goal']!['requests'], 32);
    expect(probes['session']!['requests'], 10);
    expect(probes['inFlight']!['unknownCost'], greaterThan(0));
    expect(probes['fee']!['requests'], lessThan(32));
    expect(probes['fee']!['feeLeft'], lessThan(15793));
  }, timeout: const Timeout(Duration(minutes: 4)));

  group('H8.4 可控时钟与事件重建', () {
    final cases = <String, Json>{};
    Json result(String name) => cases[name]!['outcome'];
    Json session(String name) => cases[name]!['sessions'].first;

    setUpAll(() async {
      final rows = await _run('cases', 'results');
      expect(rows.length, 114);
      for (final r in rows) {
        expect(r['automatic'], 0);
        if (r['sample'] == 0) cases[r['case']] = r;
      }
      expect(cases.length, 38);
    });
    test('只暂停已提交等待，单次、累计与总期限相等时阻断', () {
      expect(session('wait2h')['budget']['waitMs'], 7200000);
      expect(session('wait2h')['budget']['activeMs'], 2200);
      for (final scope in ['call', 'active', 'total']) {
        expect(result('${scope}Before').containsKey('blocked'), isFalse);
        for (final suffix in ['At', 'After']) {
          expect(
            result('$scope$suffix')['blocked'],
            scope == 'call' ? 'unknown' : 'expired',
          );
        }
      }
      for (final name in ['rollback', 'boot', 'unavailable', 'sleep']) {
        expect(result(name)['blocked'], 'expired');
      }
    });
    test('同一时刻只有一个继续者，旧令牌、异参重放、备份不能再领权', () {
      expect(result('concurrent')['blocked'], ['checkpoint_busy']);
      expect(result('conflict')['blocked'], ['request_conflict']);
      expect(result('replay')['replayed'], isTrue);
      expect(result('backup')['blocked'], 'archived');
      expect(result('gap')['blocked'], 'checkpoint_conflict');
      expect(result('snapshot')['rebuilt'], isTrue);
    });
    test('恢复核对五份依赖，只显示四份，隐去的来源变更仍阻断交付', () {
      expect(cases['fold']!['claims'].single['verifiedUnits'], 2235);
      expect(result('fold')['before'], [2, 4, 5, 6]);
      expect(result('fold')['after'], result('fold')['before']);
      expect(result('unrelated')['after'], result('fold')['after']);
      expect(result('hidden')['blocked'], 'draft_conflict');
      expect(cases['hidden']!['drafts'], isEmpty);
    });
    test('迟到和失联完整占额，撤权后不能通过恢复获得旧材料', () {
      for (final name in ['late', 'timeout', 'transport']) {
        final budget = session(name)['budget'];
        expect(budget['unknown'], 1);
        expect(
          budget['paid'] + budget['unknownCost'] + budget['feeLeft'],
          245760,
        );
      }
      for (final name in [
        'correctedReport',
        'revoke',
        'stop',
        'edit',
        'observer',
      ]) {
        expect(result(name)['blocked'], 'draft_conflict');
      }
    });
    test('接受、拒绝及撤销只结算一次，恢复后保留后续章复查', () {
      expect(result('reject')['coverage'], [101, 101]);
      expect(result('undo')['coverage'], [101, 100, 101]);
      expect(result('downstream')['coverage'], [102, 100, 102, 102]);
      expect(result('downstream')['condition'], ['met', 'missing', 'met']);
    });
  }, timeout: const Timeout(Duration(minutes: 5)));
}
