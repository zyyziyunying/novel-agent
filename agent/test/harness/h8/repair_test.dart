import 'dart:convert';
import 'dart:io';

import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import '../../s8_acceptance_test.dart' show fixture;

const _archive = 'docs/research/runs/2027-01-01-h8-r1';
const _runner = 'agent/tool/h8r1.py';

Future<ProcessResult> _run(String script, List<String> args) => Process.run(
  'python3',
  ['-B', script, ...args],
  workingDirectory: fixture('agent').absolute.parent.path,
);

List<Json> _rows(String group) => fixture(
  '$_archive/after-$group.jsonl',
).readAsLinesSync().map((line) => jsonDecode(line) as Json).toList();

void main() {
  test('H8-R1 拒绝外部作品、供应商与未登记的命令', () async {
    for (final args in [
      ['live'],
      ['after-clocks', '--library', 'external'],
      ['before-answers', '--endpoint'],
    ]) {
      final result = await _run(_runner, args);
      expect(result.exitCode, isNot(0));
      expect(result.stderr, contains('offline only'));
      expect(result.stdout, isEmpty);
    }
  });

  test('补充验收逐行独立复算，拒绝同步篡改、缺组和交换前后记录', () async {
    for (final check in ['verify', 'check_tampering']) {
      final result = await _run('$_archive/$check.py', [
        if (check == 'verify') '--probes-only',
      ]);
      expect(result.exitCode, 0, reason: result.stderr.toString());
      expect(result.stdout, contains('PASS'));
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('重跑关闭时钟，包括同目标其他分支中未关联的新事件', () async {
    for (final group in ['clocks', 'sibling']) {
      final result = await _run(_runner, ['after-$group']);
      expect(result.exitCode, 0, reason: result.stderr.toString());
      final rows = const LineSplitter().convert(result.stdout as String);
      expect(rows.map(jsonDecode).toList(), _rows(group));
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('未关联的回答先恢复再继承，且请求号不能复用', () {
    final rows = _rows('answers');
    expect(rows, hasLength(42));
    for (final row in rows) {
      if (['A01', 'A04'].contains(row['id'])) {
        expect(row['branch']['initial'], 'checkpoint_busy');
        expect(row['branch']['created'], 0);
        expect(row['branch']['occurrences'], 1);
      }
      if (row['id'] == 'A07') expect(row['reuse'], 'request_conflict');
    }
  });

  test('更正只核回确定未发的占额，未知发送和决策总上限保持', () {
    final rows = _rows('reserves');
    expect(rows, hasLength(30));
    for (final row in rows) {
      if (row['id'] == 'R10') {
        expect(row['calls'], 0);
        continue;
      }
      final Json ledger = row['afterCorrect'];
      if (['R03', 'R07', 'R08'].contains(row['id'])) {
        expect(ledger['reserved'], 0);
        expect(row['calls'], 1);
      }
      if (row['id'] == 'R05') {
        expect(ledger['unknownCost'], 13737);
        expect(row['calls'], 0);
      }
      if (row['id'] == 'R08') {
        expect(ledger['requests'], 31);
        expect(row['old']['totals']['requests'], 32);
      }
    }
  });
}
