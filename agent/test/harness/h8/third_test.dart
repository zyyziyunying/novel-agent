import 'dart:convert';
import 'dart:io';

import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import '../../s8_acceptance_test.dart' show fixture;

const _evidence = 'docs/research/runs/2027-01-01-h8-r3';
const _driver = 'agent/tool/h8r3.py';

Future<ProcessResult> _offline(String entry, List<String> args) => Process.run(
  'python3',
  ['-B', entry, ...args],
  workingDirectory: fixture('agent').absolute.parent.path,
);

List<Json> _rows(String name) => fixture(
  '$_evidence/$name.jsonl',
).readAsLinesSync().map((line) => jsonDecode(line) as Json).toList();

void main() {
  test('H8-R3 入口只接受指定的离线模式', () async {
    for (final args in [
      ['live'],
      ['after-round', '--library', 'external'],
      ['publication', '--endpoint'],
    ]) {
      final r = await _offline(_driver, args);
      expect(r.exitCode, isNot(0));
      expect(r.stderr, contains('offline only'));
      expect(r.stdout, isEmpty);
    }
  });

  test('逐条复算 624 次对照并拒绝篡改的费用、回执及断点', () async {
    for (final name in ['verify', 'check_tampering']) {
      final r = await _offline('$_evidence/$name.py', [
        if (name == 'verify') '--probes-only',
      ]);
      expect(r.exitCode, 0, reason: r.stderr.toString());
      expect(
        r.stdout,
        contains(name == 'verify' ? '624 total' : 'rejected 183'),
      );
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('失效轮次不能消耗等待时间或挤占第四次另拟', () {
    final rows = _rows('after-round');
    expect(rows, hasLength(78));
    for (final r in rows) {
      final Json obs = r['observed'];
      if (r['id'] == 'A01') {
        expect(obs['waited']['activeMs'], 0);
        expect(obs['waited']['waitMs'], 7200000);
        expect(obs['reply'], 'ready');
        expect(obs['step'], 'ready');
        expect(r['calls'], 3);
      }
      if (r['id'] == 'A10') {
        expect(obs['allocations'].last['result'], 'add');
        expect(obs['allocations'].last['requests'], 4);
      }
    }
  });

  for (final mode in ['supplement', 'publication']) {
    test('独立复演终态和发布边界 $mode', () async {
      final r = await _offline(_driver, [mode]);
      expect(r.exitCode, 0, reason: r.stderr.toString());
      final actual = const LineSplitter().convert(r.stdout as String);
      expect(actual.map(jsonDecode).toList(), _rows('review/final-$mode'));
    }, timeout: const Timeout(Duration(minutes: 3)));
  }
}
