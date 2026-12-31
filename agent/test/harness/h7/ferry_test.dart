import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import '../../s8_acceptance_test.dart' show fixture, sample;
import 'ferry.dart' show archive;

void main() {
  late Json plan;
  late Map<String, Json> rows;
  setUpAll(() async {
    final file = fixture('$archive/cases.json').absolute;
    plan = jsonDecode(file.readAsStringSync());
    final run = await Process.run(Platform.resolvedExecutable, [
      '--disable-dart-dev',
      '--packages=${(await Isolate.packageConfig)!.toFilePath()}',
      fixture('agent/test/harness/h7/ferry.dart').absolute.path,
    ], workingDirectory: fixture('agent').absolute.parent.path);
    expect(run.exitCode, 0, reason: run.stderr.toString());
    final list = LineSplitter.split(
      run.stdout as String,
    ).map((line) => jsonDecode(line) as Json).toList();
    expect(list.map((row) => row['id']), [
      for (final b in plan['branches']) b['id'],
    ]);
    rows = {for (final row in list) row['id']: row};
    for (final b in plan['branches']) {
      expect(rows[b['id']]!['result'], b['expected']);
    }
  });
  test('渡口来信，近章、同名人物、私有信件都不能代替证词', () {
    expect(rows['near']!['matches'], 0);
    expect(rows['omitted']!['matches'], greaterThan(0));
    expect(rows['private']!['calls'], 0);
    for (final id in ['direct', 'belief']) {
      expect(rows[id]!['calls'], 2);
      expect(rows[id]!['chapter'], 2);
      expect(rows[id]!['source'], id == 'direct' ? 'prose' : 'fact');
    }
  });
  test('压缩后等待与恢复，逐份取舍、引文、余额和撤销与不中断相同', () {
    Json body(String id) => Map.of(rows[id]!)..remove('id');
    final a = body('team');
    expect(body('restart'), a);
    expect(a['calls'], 10);
    expect(a['budget']['requests'], 0);
    expect(a['consumed'], ['r2', 'r1']);
    expect(a['reports'], {'r1': true, 'r2': false});
    expect(a['ranges'], isNotEmpty);
    expect(a['undo'], true);
    expect(a['citation']['ref'], 'lead/e2-1');
    expect(rows['revoke']!['calls'], 9);
  });
  for (final position in ['none', 'before', 'after']) {
    test('跨章时序 $position，重新提取且同文恢复不复活旧稿', () {
      final r = rows[position]!;
      expect(r['reviews'], sample['expected'][position]);
      expect(r['knowledge'], position == 'before' ? [3] : []);
      expect(r['reextracted'], [2]);
      expect(r['summaryStale'], true);
      expect(r['reviewRequired'], true);
      expect(r['restored'], true);
    });
  }
}
