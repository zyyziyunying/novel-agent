import 'dart:convert';
import 'dart:io';
import 'package:test/test.dart';
import 'replay.dart' show replay;

void main() {
  test('五条轨迹、模拟发送、独立预留与结算逐项对应', () async {
    const file = 'docs/research/runs/2026-12-29-h2/trace.jsonl';
    final archive = File(file).existsSync() ? File(file) : File('../$file');
    final rows = await replay();
    expect(rows.map((r) => r['jobs'].length), [0, 1, 2, 2, 1]);
    expect(rows.map((r) => r['wires'].length), [0, 2, 4, 3, 0]);
    for (final row in rows) {
      final events = row['events'] as List;
      final charges = (row['charges'] as List).where(
        (r) => r['status'] != 'tool',
      );
      expect(row['result']['kind'], 'answer');
      expect(charges.length, row['wires'].length);
      for (final charge in charges) {
        final id = charge['id'];
        final start = events.singleWhere(
          (e) => e['kind'] == 'reserve' && e['data']['id'] == id,
        );
        final done = events.singleWhere(
          (e) => e['kind'] == 'settle' && e['data']['id'] == id,
        );
        expect(start['id'], lessThan(done['id'] as int));
        expect(charge['cost'], 119);
        expect(done['data']['cost'], charge['cost']);
        expect(start['data']['cost'], greaterThan(charge['cost'] as int));
      }
    }
    expect(rows.map(jsonEncode), archive.readAsLinesSync());
  });
}
