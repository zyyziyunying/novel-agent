import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';
import 'replay.dart' show replay;

void main() {
  test('固定脚本轨迹逐事件复算，直接、三份证据、停止、作者和主创选方法', () async {
    const file = 'docs/research/runs/2026-12-29-h1/door.jsonl';
    final archive = File(file).existsSync() ? File(file) : File('../$file');
    final rows = await replay();
    expect(rows.map((r) => r['decisions']), [1, 2, 3, 2, 1, 2, 3]);
    expect(rows.map((r) => r['tools']), [0, 1, 2, 1, 1, 2, 2]);
    for (final row in rows) {
      expect(row['replayEqual'], isTrue);
      expect(row['extraEventsOnReplay'], 0);
      expect(row['attempts'], 0);
    }
    expect(rows.map(jsonEncode), archive.readAsLinesSync());
  });
}
