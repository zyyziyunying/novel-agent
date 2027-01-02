import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import '../../s8_acceptance_test.dart' show fixture;

const _data = 'docs/research/runs/2027-01-02-h8-s2';
const _driver = 'agent/tool/h8_resume.py';

Future<ProcessResult> _offline(String script, List<String> args) => Process.run(
  'python3',
  ['-B', script, ...args],
  workingDirectory: fixture('agent').absolute.parent.path,
);

void main() {
  test('S2 只接受固定离线样本，拒绝模型、已有书库、直接启动工作进程和额外参数', () async {
    for (final args in [
      ['live'],
      ['run', '--library', 'other'],
      ['review', '--endpoint'],
      ['fault'],
      ['contender'],
    ]) {
      final result = await _offline(_driver, args);
      expect(result.exitCode, isNot(0));
      expect(result.stderr, contains('offline only'));
      expect(result.stdout, isEmpty);
    }
  });

  test('按提交边界复算三轮结果、对照与补测，三轮同步改写也要拒绝', () async {
    final check = await _offline('$_data/verify.py', ['--detail']);
    expect(check.exitCode, 0, reason: check.stderr.toString());
    final metrics = jsonDecode(
      const LineSplitter().convert(check.stdout as String).last,
    );
    expect(metrics['matrix'], {
      'kills': 78,
      'lifecycleAllowed': 6,
      'lifecycleBlocked': 18,
      'scansAllowed': 9,
      'scansBlocked': 18,
    });
    expect(metrics['measurements']['11/112']['verifiedFrames'], 0);
    final changes = await _offline('$_data/check_tampering.py', []);
    expect(changes.exitCode, 0, reason: changes.stderr.toString());
    expect(changes.stdout, contains('24 mutations rejected'));
  });

  for (final mode in ['smoke', 'supplement']) {
    test('合成库重跑 $mode，覆盖争议、独占执行、确认重试、迟到结果和交付依据', () async {
      final archive = fixture(
        '$_data/${mode == 'smoke' ? 'results' : 'supplement'}.jsonl',
      );
      final expected = archive.readAsLinesSync().where((line) {
        final row = jsonDecode(line);
        return mode == 'supplement' ||
            row['round'] == 1 &&
                [
                  'owner',
                  'pages',
                  'scans',
                  'lifecycle',
                  'unknown',
                  'integrity',
                ].contains(row['id']);
      }).toList();
      expect(expected, hasLength(mode == 'smoke' ? 6 : 7));
      final result = await _offline(_driver, [mode]);
      expect(result.exitCode, 0, reason: result.stderr.toString());
      expect(const LineSplitter().convert(result.stdout as String), expected);
    }, timeout: const Timeout(Duration(minutes: 3)));
  }
}
