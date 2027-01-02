import 'dart:convert';
import 'dart:io';

import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import '../../s8_acceptance_test.dart' show fixture;

const _data = 'docs/research/runs/2027-01-02-h8-r4';
const _driver = 'agent/tool/h8r4.py';

Future<ProcessResult> _offline(String script, List<String> args) => Process.run(
  'python3',
  ['-B', script, ...args],
  workingDirectory: fixture('agent').absolute.parent.path,
);

List<Json> _read(String path) => fixture(
  '$_data/$path.jsonl',
).readAsLinesSync().map((line) => jsonDecode(line) as Json).toList();

void main() {
  test('R4 仅可运行登记的离线场景，不接受库位置或模型地址', () async {
    for (final args in [
      ['live'],
      ['after-clock', '--endpoint'],
      ['scope', '--library', 'other'],
    ]) {
      final r = await _offline(_driver, args);
      expect(r.exitCode, isNot(0));
      expect(r.stderr, contains('offline only'));
      expect(r.stdout, isEmpty);
    }
  });

  test('独立复算 1,188 次状态转换，拒绝同时改动实付和余额', () async {
    for (final script in ['verify', 'check_tampering']) {
      final r = await _offline('$_data/$script.py', [
        if (script == 'verify') '--probes-only',
      ]);
      expect(r.exitCode, 0, reason: r.stderr.toString());
      expect(
        r.stdout,
        contains(script == 'verify' ? '1188 total' : 'rejected 1012'),
      );
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('交换取消顺序后另一分支均能回答和查证，等待不增加执行时间', () {
    final rows = _read(
      'after-cross',
    ).where((r) => ['E05', 'E06', 'E07', 'E08'].contains(r['id']));
    expect(rows, hasLength(12));
    for (final row in rows) {
      final Json o = row['obs'];
      expect(o['original']['released'], isTrue);
      expect(o['again'], o['original']);
      expect(o['other']['answers'], ['只写当时的信封。']);
      expect(o['other']['attempts'], 2);
      expect(o['other']['totals']['activeMs'], 0);
      expect(o['other']['totals']['waitMs'], 7200000);
    }
  });

  for (final key in ['scope', 'boundaries', 'ledger', 'single']) {
    test('R4 从新建合成库重放独立复审 $key', () async {
      final r = await _offline(_driver, [key]);
      expect(r.exitCode, 0, reason: r.stderr.toString());
      expect(
        const LineSplitter()
            .convert(r.stdout as String)
            .map(jsonDecode)
            .toList(),
        _read('review/$key'),
      );
    }, timeout: const Timeout(Duration(minutes: 3)));
  }
}
