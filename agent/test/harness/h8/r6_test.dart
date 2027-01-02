import 'dart:io';

import 'package:test/test.dart';

import '../../s8_acceptance_test.dart' show fixture;

const _data = 'docs/research/runs/2027-01-02-h8-r6';
const _driver = 'agent/tool/h8r6.py';

Future<ProcessResult> _run(List<String> args) => Process.run('python3', [
  '-B',
  ...args,
], workingDirectory: fixture('agent').absolute.parent.path);

void main() {
  test('R6 拒绝真实派发、指定作品和外部参数', () async {
    for (final args in [
      ['live'],
      ['run', '--library', 'existing'],
      ['smoke', '--provider'],
    ]) {
      final result = await _run([_driver, ...args]);
      expect(result.exitCode, isNot(0));
      expect(result.stdout, isEmpty);
      expect(result.stderr, contains('offline only'));
    }
  });

  test('核对同一候选的九批结果和历史基线', () async {
    final result = await _run(['$_data/verify.py']);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    expect(result.stdout, contains('PASS R6'));
  });

  test('在新库复现正式写入冲突与会话终止', () async {
    final result = await _run([_driver, 'smoke']);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    expect(
      (result.stdout as String).trim(),
      fixture('$_data/r6.jsonl').readAsLinesSync().first,
    );
  }, timeout: const Timeout(Duration(minutes: 2)));
}
