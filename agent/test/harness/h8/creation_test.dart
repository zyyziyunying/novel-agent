import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import '../../s8_acceptance_test.dart' show fixture;

const _data = 'docs/research/runs/2027-01-02-h8-s1';
const _driver = 'agent/tool/h8_creation.py';

Future<ProcessResult> _offline(String script, List<String> args) => Process.run(
  'python3',
  ['-B', script, ...args],
  workingDirectory: fixture('agent').absolute.parent.path,
);

void main() {
  test('S1 只运行固定合成批次，拒绝真实派发、作品路径与额外选项', () async {
    for (final args in [
      ['live'],
      ['run', '--endpoint'],
      ['review', '--library', 'other'],
      ['worker'],
    ]) {
      final result = await _offline(_driver, args);
      expect(result.exitCode, isNot(0));
      expect(result.stderr, contains('offline only'));
      expect(result.stdout, isEmpty);
    }
  });

  test('三轮主验收与补测逐条核验，协调改写多轮同一字段仍须拒绝', () async {
    final check = await _offline('$_data/verify.py', []);
    expect(check.exitCode, 0, reason: check.stderr.toString());
    expect(
      check.stdout,
      contains('24 x 3, 21 kills included, 8 additional cases'),
    );
    final mutations = await _offline('$_data/check_tampering.py', []);
    expect(mutations.exitCode, 0, reason: mutations.stderr.toString());
    expect(mutations.stdout, contains('rejected 16 mutations'));
  });

  test('隔离重跑 22 组创作场景，含完整离线报文、作者事务和模拟重启', () async {
    final archive = fixture('$_data/results.jsonl.gz').readAsBytesSync();
    final rows = const LineSplitter().convert(
      utf8.decode(gzip.decode(archive)),
    );
    final expected = rows.where((line) {
      final data = jsonDecode(line);
      return data['round'] == 1 && !['goal', 'cuts'].contains(data['id']);
    }).toList();
    expect(expected, hasLength(22));
    final result = await _offline(_driver, ['smoke']);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    expect(const LineSplitter().convert(result.stdout as String), expected);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
