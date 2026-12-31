import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import '../../../tool/h8_baseline.dart' as baseline;
import '../../../tool/h8_evidence.dart';
import '../../s8_acceptance_test.dart' show fixture;

void main() {
  final Json plan = jsonDecode(
    fixture('$archive/cases.json').readAsStringSync(),
  );
  final Json prior = jsonDecode(
    fixture(
      'docs/research/runs/2026-12-31-h7-free-02/free.json',
    ).readAsStringSync(),
  );
  final String policy = prior['retrieval']['policy'];
  final sources = <String, List<Probe>>{};
  Trail path(String name, {bool split = false}) =>
      Trail(plan, 100, sources[name]!, split: split, policy: policy);

  setUpAll(() {
    for (final String profile in plan['profiles']) {
      final site = AuthorSite.create();
      late Database sql;
      final db = site.open(onOpen: (d) => sql = d);
      try {
        prepare(sql, plan, 100, profile);
        sources[profile] = collect(db, plan, 100, profile, count: 20);
      } finally {
        db.close();
        Directory('.local/${site.token}').deleteSync(recursive: true);
      }
    }
  });

  test('同长度高重复只有两个位置，低重复每个命中独立且不带改口，未采用版本不补空项', () {
    final repeated = sources['repeat']!, independent = sources['distinct']!;
    expect(repeated.map((p) => p.hit!['chapter']).toSet(), {2, 99});
    expect(repeated.map((p) => p.query).toSet(), hasLength(20));
    expect(independent.map((p) => p.hit!['chapter']).toSet(), hasLength(20));
    for (final p in [...repeated, ...independent]) {
      expect(p.hit!['quote'], hasLength(447));
      expect(p.hit!['quote'], isNot(contains('安九')));
    }
    final mixed = sources['mixed']!;
    expect(mixed.where((p) => p.hit == null).map((p) => p.query), [
      '空05',
      '空10',
      '空15',
      '空20',
    ]);
    expect(mixed.every((p) => p.scan == 198000), isTrue);
  });

  test('分步目录没有引文，首次回读才取得引用，同位置不同船号不重复回读', () async {
    final t = path('repeat', split: true);
    final first = await baseline.replay(
      t,
      turns: 1,
      cap: 16384,
      compress: true,
    );
    expect(first['result'], 'gap');
    expect(first['last']['response']['kind'], 'ask');
    expect(first['last']['required'], isEmpty);
    expect(t.turns[0].event['observation']['matches'], isEmpty);
    expect(t.turns[1].event['decision']['name'], 'read');
    expect(t.turns[1].required, {'e1'});
    expect(t.turns.last.required, {'e1', 'e2'});
    expect(t.turns.last.citations, ['e1']);
    expect(
      t.turns.where((t) => t.event['decision']['name'] == 'read'),
      hasLength(2),
    );
    expect(t.task['policy'], contains('128 个 UTF-16'));
  });

  test('混合分布的改口只在回读后生效，旧话不能当成当前结论', () async {
    final direct = path('mixed'), split = path('mixed', split: true);
    expect(direct.turns[2].citations, ['e1', 'e3']);
    expect(direct.turns[3].citations, ['e1', 'e4']);
    expect(direct.turns[4].answer, contains(plan['correction']));
    expect(split.turns[6].answer, contains(plan['initial']));
    expect(split.turns[7].answer, contains(plan['correction']));
    expect(split.turns[7].required, {'e1', 'e2', 'e3', 'e4'});
    final result = await baseline.replay(
      split,
      turns: 9,
      cap: 16384,
      compress: true,
    );
    expect(result['last']['response']['refs'], ['e1', 'e4']);
    expect(
      result['last']['response']['text'],
      isNot(contains(plan['initial'])),
    );
  });

  test('首次超限立即停止，拒绝帧从累计与峰值中排除，恰好等于硬限可用', () async {
    final t = path('distinct');
    Future<Json> single(int cap) =>
        baseline.replay(t, turns: 1, cap: cap, compress: false);
    final int size = (await single(16384))['peak'];
    expect((await single(size))['result'], 'complete');
    final stopped = await single(size - 1);
    expect(stopped['result'], 'inputLimit');
    expect(stopped['delivered'], 0);
    expect(stopped['peak'], 0);
    expect(stopped['total'], 0);
    expect(stopped['last']['response'], isNull);
    expect(stopped['frames'].single.first, size);
    final later = await baseline.replay(
      t,
      turns: 20,
      cap: 8192,
      compress: true,
    );
    final frames = List<List>.from(later['frames']);
    expect(frames.length, later['delivered'] + 1);
    expect(frames.removeLast().first, greaterThan(8192));
    expect(frames.every((f) => f.first <= 8192), isTrue);
    expect(later['total'], frames.fold<int>(0, (a, f) => a + (f.first as int)));
  });

  test('只在直接重复路径折叠，分步路径开关两组保持原报文', () async {
    for (final split in [false, true]) {
      final t = path('repeat', split: split);
      Future<Json> run(bool compress) =>
          baseline.replay(t, turns: 20, cap: 8192, compress: compress);
      final raw = await run(false), bounded = await run(true);
      expect(raw['result'], 'inputLimit');
      if (split) {
        expect(bounded['proof'], raw['proof']);
        expect(bounded['last']['ranges'], isEmpty);
      } else {
        expect(bounded['result'], 'complete');
        expect(bounded['last']['ranges'], isNotEmpty);
        expect(bounded['last']['response']['refs'], ['e1']);
      }
    }
  });

  test('删除必需项、修改作者要求、换成错误版本或重复动作均不能通过', () async {
    final t = path('distinct');
    Json view() => {
      ...t.task,
      'remaining': <String, dynamic>{},
      'history': [t.turns.first.event],
    };
    expect(
      () => baseline.grade(t, 1, {}, {...view(), 'history': []}),
      throwsStateError,
    );
    expect(
      () => baseline.grade(t, 1, {}, {...view(), 'goal': '换目标'}),
      throwsStateError,
    );
    t.pins['e1']!['version'] = 'unused2';
    await expectLater(
      baseline.replay(t, turns: 1, cap: 16384, compress: true),
      throwsA(isA<Denied>().having((e) => e.reason, 'reason', 'evidenceGap')),
    );
    final p = sources['repeat']!.first;
    expect(
      () => Trail(plan, 100, [p, p], split: true, policy: policy),
      throwsStateError,
    );
  });

  test('命令拒绝外部路径或执行参数', () async {
    await expectLater(baseline.main(['live']), throwsFormatException);
    await expectLater(
      baseline.main(['--library', 'other']),
      throwsFormatException,
    );
  });

  test('第 101 章作者路径独立计次，重启后可撤销，更正与撤权阻止旧稿', () async {
    final runner = await Process.run(Platform.resolvedExecutable, [
      '--disable-dart-dev',
      '--packages=${(await Isolate.packageConfig)!.toFilePath()}',
      fixture('agent/test/harness/h8/author.dart').absolute.path,
    ], workingDirectory: fixture('agent').absolute.parent.path);
    expect(runner.exitCode, 0, reason: runner.stderr.toString());
    final rows = LineSplitter.split(
      runner.stdout as String,
    ).map((line) => jsonDecode(line) as Json).toList();
    expect(rows.map((r) => r['id']), [for (final b in plan['author']) b['id']]);
    final byId = {for (final r in rows) r['id']: r};
    expect(byId['correct']!['decisions'], [2, 2]);
    expect(byId['correct']!['oldDraft'], 'draft_conflict');
    expect(byId['revoke']!['drafts'], 0);
    expect(byId['private']!['calls'], 0);
    expect(byId['reject']!['coverage'], [101, 101]);
    expect(byId['accept']!['coverage'], [101, 100, 101]);
    expect(byId['restart'], {...byId['accept']!, 'id': 'restart'});
  });
}
