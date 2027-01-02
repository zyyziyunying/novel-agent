import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import '../../s8_acceptance_test.dart' show fixture;

const _dir = 'docs/research/runs/2027-01-02-h8-s3';
const _driver = 'agent/tool/h8_integrated.py';

Future<ProcessResult> _run(String script, [List<String> args = const []]) =>
    Process.run('python3', [
      '-B',
      script,
      ...args,
    ], workingDirectory: fixture('agent').absolute.parent.path);

void main() {
  test('综合入口拒绝已有作品、真实派发、内部故障进程和额外参数', () async {
    for (final args in [
      ['live'],
      ['run', '--library', 'existing'],
      ['smoke', '--provider'],
      ['fault'],
      ['worker'],
      ['paired'],
    ]) {
      final result = await _run(_driver, args);
      expect(result.exitCode, isNot(0));
      expect(result.stdout, isEmpty);
      expect(result.stderr, contains('offline only'));
    }
  });

  test('复算同一产物上的冻结行为、三轮完整创作及交替配对', () async {
    final result = await _run('$_dir/verify.py', ['--detail']);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    final data = jsonDecode(
      const LineSplitter().convert(result.stdout as String).last,
    );
    expect(data['story']['groups'], 27);
    expect(data['story']['kills'], 9);
    expect(data['story']['perRound']['complete']['callsByActor'], {
      'lead': 8,
      'r1': 2,
      'r2': 2,
    });
    expect(data['cross'], {
      'rounds': 3,
      'blocked': 24,
      'allowed': 12,
      'blindFrames': 36,
      'folds': 6,
      'retryCallbacks': 3,
    });
    expect(data['paired']['passed'], isTrue);
    expect(data['paired']['workloads']['112']['wins'], greaterThanOrEqualTo(5));
  });

  test('同步改写各轮结果、混用构建或偷换工作量都应被拒绝', () async {
    final result = await _run('$_dir/check_tampering.py');
    expect(result.exitCode, 0, reason: result.stderr.toString());
    expect(result.stdout, contains('PASS 73 mutations rejected'));
  });

  test('从合成空库运行完整创作和五项交叉检查，保留接受响应丢失时的原版本', () async {
    final result = await _run(_driver, ['smoke']);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    final actual = const LineSplitter().convert(result.stdout as String);
    expect(actual, hasLength(2));
    for (final (i, name) in ['story', 'cross'].indexed) {
      final raw = gzip.decode(
        fixture('$_dir/$name.jsonl.gz').readAsBytesSync(),
      );
      expect(actual[i], const LineSplitter().convert(utf8.decode(raw)).first);
    }
    final story = jsonDecode(actual.first)['result'];
    expect(story['priorReceipt'], story['receipt']);
    expect(story['receipt']['version'], story['accepted']['head']);
    expect(story['rebuilt']['reviews'], [102]);
    expect(story['accepted']['body'], '潮声里林舟说，他只在渡船名册上读过陈默的名字。灯火未灭。');
  }, timeout: const Timeout(Duration(minutes: 3)));
}
