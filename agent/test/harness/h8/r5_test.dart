import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import '../../s8_acceptance_test.dart' show fixture;

const _data = 'docs/research/runs/2027-01-02-h8-r5';
const _driver = 'agent/tool/h8r5.py';

Future<ProcessResult> _offline(List<String> args) => Process.run('python3', [
  '-B',
  ...args,
], workingDirectory: fixture('agent').absolute.parent.path);

void main() {
  test('R5 不接受作品、真实派发、外部断点或附加参数', () async {
    for (final args in [
      ['live'],
      ['fault'],
      ['run', '--library', 'existing'],
      ['smoke', '--provider'],
    ]) {
      final result = await _offline([_driver, ...args]);
      expect(result.exitCode, isNot(0));
      expect(result.stdout, isEmpty);
      expect(result.stderr, contains('offline only'));
    }
  });

  test('核对原始反例、补测、同一候选的回归和配对门槛', () async {
    final result = await _offline(['$_data/verify.py']);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    expect(result.stdout, contains('PASS R5'));
  });

  test('在新库复现第六次审核和三组补测，对照首轮全部观察', () async {
    final result = await _offline([_driver, 'smoke']);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    final rows = const LineSplitter().convert(result.stdout as String);
    expect(rows, [
      ...fixture('$_data/extra.jsonl').readAsLinesSync().take(11),
      ...fixture('$_data/r5.jsonl').readAsLinesSync().take(3),
    ]);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
