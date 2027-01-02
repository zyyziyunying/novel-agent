import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import '../../s8_acceptance_test.dart' show fixture;

const _data = 'docs/research/runs/2027-01-02-h8-d1';
const _driver = 'agent/tool/h8d1.py';

Future<ProcessResult> _offline(String script, List<String> args) => Process.run(
  'python3',
  ['-B', script, ...args],
  workingDirectory: fixture('agent').absolute.parent.path,
);

void main() {
  test('D1 只接受已登记离线批次，拒绝模型和书库参数', () async {
    for (final args in [
      ['live'],
      ['first', '--endpoint'],
      ['review', '--library', 'other'],
    ]) {
      final result = await _offline(_driver, args);
      expect(result.exitCode, isNot(0));
      expect(result.stderr, contains('offline only'));
      expect(result.stdout, isEmpty);
    }
  });

  test('保留 R4 共用题，三轮重算主创选择、收件、完整报文和费用', () async {
    final result = await _offline('$_data/verify.py', [
      '--probes-only',
      '--detail',
    ]);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    expect(result.stdout, contains('612 total, 192 branches x 3, 72 kills'));
    final metrics = jsonDecode(
      const LineSplitter().convert(result.stdout as String).last,
    );
    expect(metrics['wire']['reservations'], 2880);
    expect(metrics['wire']['collections'], 360);
    expect(metrics['actual']['callbacks'], 2871);
    expect(metrics['actual']['unknown'], 36);
    expect(metrics['kills'], {'done': 48, 'unknown': 18, 'answered': 6});
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('协调改写多轮记录或删减分支均不能通过验收', () async {
    final result = await _offline('$_data/check_tampering.py', []);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    expect(jsonDecode(result.stdout as String)['total'], 88);
  }, timeout: const Timeout(Duration(minutes: 2)));

  for (final (mode, snapshot) in [
    ('early', 'early'),
    ('prior', 'clock-prior'),
    ('review', 'final'),
  ]) {
    test('用独立合成库重放 D1 复审 $snapshot，逐条保留失败与修复证据', () async {
      final result = await _offline(_driver, [mode]);
      expect(result.exitCode, 0, reason: result.stderr.toString());
      final expected = fixture(
        '$_data/review/$snapshot.jsonl',
      ).readAsStringSync();
      expect(const LineSplitter().convert(expected), hasLength(30));
      expect(result.stdout, expected);
    }, timeout: const Timeout(Duration(minutes: 2)));
  }
}
