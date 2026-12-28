import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import 'support/library_commands.dart';

Occurrence event(
  String text, {
  String? value,
  String? observer,
  String subject = '信封',
  String property = '持有者',
  int start = 0,
  List<String> dependencies = const [],
  String operation = 'set',
}) => Occurrence.fromJson({
  'subject': subject,
  'property': property,
  'observer': observer,
  'value': value ?? text,
  'actors': ['林舟'],
  'operation': operation,
  'dependencies': dependencies,
  'evidence': {'start': start, 'end': start + text.length, 'text': text},
});

class RecordingModel extends FixtureNovelModel implements ChapterExtractor {
  final calls = <ChapterInput>[];
  FutureOr<List<Occurrence>> Function(ChapterInput) run = (c) => [
    event(c.body),
  ];
  @override
  Future<List<Occurrence>> extractChapter(ChapterInput c) async {
    calls.add(c);
    return run(c);
  }
}

Json plan(
  String version, {
  String point = 'letter',
  int first = 1,
  int last = 1,
  List<String> outcomes = const ['拆信', '揭名'],
}) => {
  'point': point,
  'version': version,
  'title': '林舟拆信',
  'actors': ['林舟'],
  'requires': '持有信封',
  'outcomes': outcomes,
  'first': first,
  'last': last,
  'dependencies': [],
};

void main() {
  late Directory dir;
  late SqliteLibrary store;
  late Database sql;
  late LibraryService service;
  late RecordingModel model;
  var sequence = 0;
  void open() {
    store = SqliteLibrary.open(dir, onOpen: (db) => sql = db);
    service = LibraryService(store, model: model);
  }

  void restart() {
    store.close();
    open();
  }

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('s3-');
    model = RecordingModel();
    open();
    await service.executeChange(createWork());
  });
  tearDown(() {
    store.close();
    dir.deleteSync(recursive: true);
  });
  LibraryCommand request(String op, [Json payload = const {}]) => command(
    's3-${sequence++}',
    store.revision,
    op,
    payload,
    target: CommandTarget.work('work-a'),
  );
  Future<Json> act(String op, [Json payload = const {}]) =>
      service.executeChange(request(op, payload));
  Future<void> add(int number, String text) async {
    await act('createChapter', {'chapterId': 'c$number', 'title': '来信'});
    if (text.isNotEmpty) {
      await act('saveChapter', {'chapterId': 'c$number', 'body': text});
    }
  }

  Json page(int n, {String? node}) =>
      store.story('work-a', n, historical: node);
  Json current(int n) => page(n)['node'];
  String id(int n) => current(n)['basis']['id'];
  Json status(String version, int n, {String? node}) =>
      (page(n, node: node)['plans'] as List).singleWhere(
        (r) => r['plan']['version'] == version,
      );
  Future<void> choose(Json p) async {
    await act('savePlan', p);
    await act('choosePlan', {'version': p['version']});
  }

  test('选定计划固定到提案，换版后拒绝旧候选，未采用备选不改变来源', () async {
    await choose(plan('v1'));
    expect((await store.load()).works.single.chapters, isEmpty);
    await act('proposeChapter', {'instruction': '开篇'});
    final proposal =
        (await store.load()).works.single.proposals.single.proposal;
    expect(proposal.context['selectedPlans'], [plan('v1')]);
    await choose(plan('v2'));
    await expectLater(
      act('acceptProposal', {'proposalId': proposal.id}),
      throwsA(
        isA<LibraryFailure>().having((e) => e.code, 'code', 'version_conflict'),
      ),
    );
    await act('rejectProposal', {'proposalId': proposal.id});
    expect(page(1)['covered'], 0);
    expect((await store.load()).works.single.chapters, isEmpty);
    await act('proposeChapter', {'instruction': '开篇'});
    final next = (await store.load()).works.single.proposals.last.proposal.id;
    await act('savePlan', plan('v3'));
    await act('acceptProposal', {'proposalId': next});
    await act('rebuildMemory');
    expect(page(1)['bound'], ['v2']);
    expect(page(1)['covered'], 1);
    expect(status('v1', 1)['status'], 'replaced');
  });

  test('第 12 章部分实现，正文事实独立于选定与延后，未实现需明确核对', () async {
    await choose(plan('p12', first: 12, last: 12));
    for (var i = 1; i < 12; i++) {
      await add(i, '铺垫$i');
    }
    const body = '林舟拆信，名字模糊。';
    await add(12, body);
    model.run = (c) => c.number == 12
        ? [
            event('拆信', start: 2, property: '状态'),
            event('名字模糊', start: 5, property: '墨迹'),
          ]
        : [];
    await choose(plan('p14', first: 14, last: 14, outcomes: ['揭名']));
    await act('rebuildMemory');
    expect(status('p12', 12)['progress'], 'partial');
    expect(page(12)['bound'], ['p12']);
    expect((page(12)['state'] as List).map((v) => v['value']), ['拆信', '名字模糊']);
    expect(jsonEncode(model.calls.last.toJson()), isNot(contains('揭名')));
    final original = id(12);
    await act('archivePlan', {'version': 'p12'});
    await add(13, '雨停了。');
    await add(14, '依然无法辨认。');
    await act('rebuildMemory');
    expect(status('p14', 14)['progress'], 'pending');
    await act('reviewPlan', {'version': 'p14', 'node': id(14)});
    restart();
    expect(id(12), original);
    expect(status('p12', 12)['progress'], 'partial');
    expect(status('p14', 14)['progress'], 'unmet');
    expect(status('p14', 12)['progress'], 'pending');
    expect(current(14)['events'], isEmpty);
    expect(page(15)['node'], isNull);
  });

  test('一项规划跨章实现，同一事件关联多个目标，取消关联不撤销转移', () async {
    await choose(plan('a', last: 2, outcomes: ['拆信', '交信']));
    await choose(
      plan('b', point: 'other', first: 2, last: 2, outcomes: ['发现谎言']),
    );
    await add(1, '拆信');
    await add(2, '交信');
    await act('rebuildMemory');
    expect(status('a', 1)['progress'], 'partial');
    expect(status('a', 2)['progress'], 'complete');
    final change = {'version': 'b', 'node': id(2), 'event': 0, 'outcome': 0};
    await act('linkOutcome', {...change, 'linked': true});
    expect(status('b', 2)['progress'], 'complete');
    expect(page(2)['state'], hasLength(1));
    await act('linkOutcome', {...change, 'linked': false});
    expect(status('a', 2)['progress'], 'complete');
    expect(page(2)['state'], hasLength(1));
    expect((page(2)['state'] as List).single['value'], '交信');
    await expectLater(
      act('linkOutcome', {...change, 'event': 1, 'linked': true}),
      throwsA(isA<LibraryFailure>()),
    );
    final original = id(2);
    final first = current(1)['basis']['versionId'];
    await act('saveChapter', {'chapterId': 'c1', 'body': '未拆信'});
    expect(page(2)['node'], isNull);
    expect(status('a', 2, node: original)['progress'], 'complete');
    await act('restoreVersion', {'chapterId': 'c1', 'versionId': first});
    expect(id(2), original);
    expect(model.calls.length, 2);
    expect((await store.load()).works.single.chapters.last.needsReview, true);
  });

  test('按时点分别查询客观状态与两人认知，后续撤销不倒灌', () async {
    for (final (i, text) in [
      '林舟持有未拆的信',
      '读到指认陈默',
      '转述给阿岚，交出信封',
      '信封焚毁',
    ].indexed) {
      await add(i + 1, text);
    }
    model.run = (c) => switch (c.number) {
      1 => [event(c.body, value: '林舟'), event('未拆', start: 4, property: '状态')],
      2 => [
        event(
          c.body,
          observer: '林舟',
          property: '指认',
          value: '陈默（未证实）',
          dependencies: [c.previousId!],
        ),
      ],
      3 => [
        event('转述给阿岚', observer: '阿岚', property: '指认', value: '听林舟转述陈默'),
        event('交出信封', start: 6, value: '阿岚'),
      ],
      _ => [event(c.body, operation: 'remove')],
    };
    await act('rebuildMemory');
    List<String> facts(int n) => [
      for (final v in page(n)['state']) '${v['observer']}:${v['value']}',
    ];
    expect(facts(1), containsAll(['null:林舟', 'null:未拆']));
    expect(facts(2), contains('林舟:陈默（未证实）'));
    expect(facts(2), isNot(contains('阿岚:听林舟转述陈默')));
    expect(facts(3), containsAll(['null:阿岚', '阿岚:听林舟转述陈默']));
    expect(facts(4), isNot(contains('null:阿岚')));
    expect(model.calls.length, 4);
  });

  test('前 100 章只提取一次，第 101 章增量补建，检查点与完整回放等价', () async {
    for (var i = 1; i <= 100; i++) {
      await add(i, '第$i章');
    }
    await act('rebuildMemory');
    expect(model.calls.length, 100);
    expect(
      sql.select('SELECT 1 FROM nodes WHERE checkpoint IS NOT NULL').length,
      10,
    );
    restart();
    await add(101, '第101章');
    final cmd = request('rebuildMemory');
    await service.executeChange(cmd);
    expect((await service.executeChange(cmd))['reused'], true);
    expect(model.calls.map((c) => c.number), List.generate(101, (i) => i + 1));
    for (final n in [9, 10, 11, 99, 100, 101]) {
      expect(
        store.stateAt('work-a', n),
        store.stateAt('work-a', n, fromStart: true),
      );
    }
    expect(store.covered('work-a'), 101);
    expect(model.calls.last.body, '第101章');
    expect(jsonEncode(model.calls.last.toJson()), isNot(contains('第99章')));
  });

  test('第二章失败后重启，原命令从缺口续做，不重复发布', () async {
    await add(1, '第一章');
    await add(2, '第二章');
    model.run = (c) {
      if (c.number == 2) throw StateError('断线');
      return [event(c.body)];
    };
    final cmd = request('rebuildMemory');
    await expectLater(
      service.executeChange(cmd),
      throwsA(isA<LibraryFailure>()),
    );
    expect(store.receipt(cmd.requestId), isNull);
    expect(page(1)['covered'], 1);
    final first = id(1);
    restart();
    model.run = (c) => [event(c.body)];
    await service.executeChange(cmd);
    expect(id(1), first);
    expect(model.calls.map((c) => c.number), [1, 2, 2]);
    final second = id(2);
    await act('reextractMemory', {'number': 2});
    expect(id(1), first);
    expect(id(2), isNot(second));
    expect(page(2, node: second)['current'], false);
  });

  test('生成中改稿拒绝迟到结果，相同请求共享一次调用', () async {
    await add(1, '原文');
    final pending = Completer<List<Occurrence>>();
    final started = Completer<void>();
    model.run = (c) {
      started.complete();
      return pending.future;
    };
    final cmd = request('rebuildMemory');
    final both = Future.wait([
      service.executeChange(cmd),
      service.executeChange(cmd),
    ]);
    await started.future;
    await act('saveChapter', {'chapterId': 'c1', 'body': '新版'});
    pending.complete([event('原文')]);
    await expectLater(
      both,
      throwsA(
        isA<LibraryFailure>().having((e) => e.code, 'code', 'version_conflict'),
      ),
    );
    expect(model.calls.length, 1);
    expect(page(1)['node'], isNull);
    expect(store.receipt(cmd.requestId), isNull);
  });

  test('空章、错误引文、非法依赖、切断代理对与乱序结果均不发布', () async {
    await add(1, '');
    await expectLater(act('rebuildMemory'), throwsA(isA<LibraryFailure>()));
    expect(model.calls, isEmpty);
    await act('saveChapter', {'chapterId': 'c1', 'body': '🚢甲乙'});
    for (final bad in [
      [event('假')],
      [
        event('🚢', dependencies: ['outside']),
      ],
      [event('🚢'.substring(0, 1))],
      [event('乙', start: 3), event('甲', start: 2)],
    ]) {
      model.run = (_) => bad;
      await expectLater(act('rebuildMemory'), throwsA(isA<LibraryFailure>()));
      expect(page(1)['node'], isNull);
    }
    expect(page(1)['covered'], 0);
    expect((await store.load()).works.single.chapters.single.body, '🚢甲乙');
  });

  test('S2 整书记忆保留供历史查询，缺少逐章依据时不能直接续写', () async {
    await add(1, '旧版本正文');
    final original = (await store.load()).works.single;
    final snapshot = MemorySnapshot(
      id: 's2',
      sourceHeads: original.currentHeads,
      facts: [
        StoryFact(
          text: '旧记录',
          chapterId: 'c1',
          versionId: original.chapters.single.head,
          evidence: '正文',
        ),
      ],
    );
    sql.execute('INSERT INTO memories VALUES(?,?,?,0)', [
      'work-a',
      's2',
      jsonEncode(snapshot.toJson()),
    ]);
    sql.execute("UPDATE works SET memory='s2' WHERE id='work-a'");
    restart();
    expect(store.memory('work-a', 's2'), snapshot.toJson());
    expect(page(1)['covered'], 0);
    expect(store.index()['works'].single['memoryId'], isNull);
    await expectLater(
      act('proposeChapter', {'instruction': '继续'}),
      throwsA(
        isA<LibraryFailure>().having((e) => e.code, 'code', 'memory_stale'),
      ),
    );
    expect(model.calls, isEmpty);
    await act('rebuildMemory');
    expect(page(1)['covered'], 1);
    expect(store.memory('work-a', 's2'), snapshot.toJson());
  });
  test('作品隔离与请求去重，另一作品不能核对或引用本作节点', () async {
    final save = request('savePlan', plan('v1'));
    await service.executeChange(save);
    expect((await service.executeChange(save))['reused'], true);
    await add(1, '拆信');
    await act('rebuildMemory');
    final node = id(1);
    await service.executeChange(createWork(store.revision, 'work-b'));
    expect(
      () => store.story('work-b', 1, historical: node),
      throwsFormatException,
    );
    await expectLater(
      service.executeChange(
        command('wrong-owner', store.revision, 'choosePlan', {
          'version': 'v1',
        }, target: CommandTarget.work('work-b')),
      ),
      throwsA(isA<LibraryFailure>()),
    );
    expect(store.story('work-b', 1)['plans'], isEmpty);
    expect(status('v1', 1)['status'], 'candidate');
    expect(page(1)['plans'], hasLength(1));
  });
  test('单章输入超预算时不调用模型、不截断正文，不发布记忆', () async {
    final text = '山' * 24000;
    await add(1, text);
    await expectLater(
      act('rebuildMemory'),
      throwsA(
        isA<LibraryFailure>().having(
          (e) => e.message,
          'message',
          contains('24000'),
        ),
      ),
    );
    expect(model.calls, isEmpty);
    expect(page(1)['node'], isNull);
    expect((await store.load()).works.single.chapters.single.body, text);
  });
}
