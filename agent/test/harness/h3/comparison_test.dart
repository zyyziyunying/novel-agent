import 'dart:convert';
import 'dart:io';

import 'package:novel_agent/src/harness/protocol.dart' show digest;
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import 'replay.dart' as h3;

void main() {
  final Json baseline = h3.read('${h3.archive}/paths.json');
  final Json rows = baseline['rows'];
  test('全部适用题次在两个新目录各运行一次，重放无新增，归一化后与独立归档相同', () async {
    h3.verify(baseline);
    for (var i = 0; i < 2; i++) {
      final fresh = await h3.rebuild();
      h3.verify(fresh);
      for (final key in h3.matrix) {
        expect(
          digest(fresh['rows'][key]),
          digest(rows[key]),
          reason: '$i / $key',
        );
      }
      expect(digest(fresh), digest(baseline));
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('墙钟与各题绑定，等待未重叠，旧路径不虚构拆分耗时', () {
    final times = File(
      '${h3.archive}/time.jsonl',
    ).readAsLinesSync().map(jsonDecode);
    expect(times.map((j) => j['key']), h3.matrix);
    for (final j in times) {
      final r = rows[j['key']]['record'];
      final int total = j['total'];
      expect(total, greaterThan(0));
      if (['A', 'B'].contains(r['group']) ||
          !['answer', 'replace'].contains(r['result']['kind'])) {
        expect(j['first'], isNull);
      } else {
        expect(j['first'], inInclusiveRange(0, total));
      }
      int last = 0;
      for (final span in j['wait']) {
        expect(span[0], inInclusiveRange(last, total));
        expect(span[1], inInclusiveRange(span[0], total));
        last = span[1];
      }
      expect(
        j['wait'].length,
        (r['events'] as List).where((e) => e['kind'] == 'wait').length,
      );
    }
  });

  test('手算潮声铺选区和整章交叠，429 的第三次未释放，第四次明确重试', () {
    final a = rows['A/tide-edit']['metrics'];
    expect(a['unique'], 59 + 39);
    expect(a['repeat'], 21 + 59 + 21);
    final b = rows['B/tide-retry']['metrics'];
    expect(
      [b['attempts'], b['knownCost'], b['unknown'], b['held']],
      [4, 3 * 120, 1, 1958 + 4096],
    );
    final c = rows['C/tide-edit']['metrics'];
    expect(c['repeat'], 21 * 2);
    expect(c['unique'], a['unique']);
    expect(rows['D/tide-edit']['metrics']['repeat'], c['repeat']);
  });

  test('只看失败组时单位交付开销不可计算', () {
    final summary = h3.summarize({'C/denied': rows['C/denied']});
    expect(summary['C']['perQualified'].values, everyElement(isNull));
  });

  void corrupt(String title, String key, void Function(Json) edit) {
    test('复算拒绝$title', () {
      final Json r = jsonDecode(jsonEncode(rows[key]['record']));
      edit(r);
      expect(() => h3.audit(r, baseline['wires']), throwsStateError);
    });
  }

  corrupt('删派发', 'B/tide-retry', (r) => r['calls'].removeAt(2));
  corrupt('复制结算（重新编号）', 'D/pair', (r) {
    final events = r['events'] as List;
    events.add({
      ...events.firstWhere((e) => e['kind'] == 'settle') as Json,
      'id': events.length + 1,
    });
  });
  corrupt('对换路径', 'C/unique', (r) => r['group'] = 'D');
  corrupt(
    '串换工作稿',
    'D/tide-edit',
    (r) =>
        r['result']['preview'] = rows['D/short']['record']['result']['preview'],
  );
  corrupt(
    '把中断的未知量记为零',
    'C/interrupt',
    (r) => r['calls'].first['usage'] = [0, 0],
  );
  corrupt('丢失一份报告', 'D/reverse', (r) => r['result']['refs'].removeLast());
  corrupt(
    '删除工具账',
    'C/before',
    (r) => r['charges'].removeWhere((e) => e['status'] == 'tool'),
  );
  test('同内容不同题次也不能串换整行或删除零委派样例', () {
    final Json copy = jsonDecode(jsonEncode(baseline));
    copy['rows']['D/short'] = copy['rows']['C/short'];
    expect(() => h3.verify(copy), throwsStateError);
    copy['rows'].remove('D/short');
    expect(() => h3.verify(copy), throwsStateError);
  });
}
