import 'dart:convert';
import 'dart:io';

import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import '../../s8_acceptance_test.dart' show fixture;

const _archive = 'docs/research/runs/2027-01-01-h8-r2';
const _runner = 'agent/tool/h8r2.py';

Future<ProcessResult> _run(String script, List<String> args) => Process.run(
  'python3',
  ['-B', script, ...args],
  workingDirectory: fixture('agent').absolute.parent.path,
);

List<Json> _rows(String mode) => fixture(
  '$_archive/$mode.jsonl',
).readAsLinesSync().map((line) => jsonDecode(line) as Json).toList();

void main() {
  test('H8-R2 只接受登记的合成环境模式', () async {
    for (final args in [
      ['live'],
      ['after-time', '--endpoint'],
      ['before-cancel', '--library', 'external'],
    ]) {
      final result = await _run(_runner, args);
      expect(result.exitCode, isNot(0));
      expect(result.stderr, contains('offline only'));
      expect(result.stdout, isEmpty);
    }
  });

  test('独立复算同题与修复专属断点，拒绝篡改对照', () async {
    for (final name in ['verify', 'check_tampering']) {
      final result = await _run('$_archive/$name.py', [
        if (name == 'verify') '--probes-only',
      ]);
      expect(result.exitCode, 0, reason: result.stderr.toString());
      expect(result.stdout, contains('PASS'));
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('实际入口只允许累计期限以内的调用，迟到不能抵消越限', () async {
    final result = await _run(_runner, ['after-time']);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    final live = const LineSplitter().convert(result.stdout as String);
    expect(live.map(jsonDecode).toList(), _rows('after-time'));
    final rows = _rows('after-time');
    expect(rows, hasLength(36));
    for (final r in rows) {
      for (final e in r['entries']) {
        expect(e['activeMs'], lessThan(180000));
      }
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('取消只发布原号回执，双中断后能推进、再恢复、更正', () {
    final rows = _rows('after-cancel');
    expect(rows, hasLength(63));
    for (final row in rows) {
      expect(row['automatic'], 0);
      expect(row['headsPreserved'], isTrue);
      expect(row['coveragePreserved'], isTrue);
      if (row['id'] == 'C03') {
        expect(row['step'], 'request_conflict');
        expect(row['retry'], 'cancelChild');
      }
      if (row['id'] == 'D01') {
        expect(row['reader'], 'notExecuted');
        expect(row['step'], 'waiting');
        expect(row['again'], 'waiting');
        expect(row['correct'], 'correct');
      }
    }
  });
}
