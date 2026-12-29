import 'dart:async';
import 'dart:io';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import 'story_test.dart' show RecordingModel, event, plan;
import 'support/library_commands.dart';
import 'support/library_server.dart';

class _Model extends RecordingModel {
  Completer<void>? wait;
  @override
  Future<ModelDraft> assessImpact(Json input) async {
    if (wait != null) await wait!.future;
    return super.assessImpact(input);
  }
}

void main() {
  const w = 'work-a';
  late Directory root;
  late Database sql;
  late SqliteLibrary db;
  late LibraryService service;
  late _Model model;
  int seq = 0;
  void open() {
    db = SqliteLibrary.open(
      Directory('${root.path}/data'),
      onOpen: (v) => sql = v,
    );
    service = LibraryService(db, model: model);
  }

  setUp(() async {
    root = Directory.systemTemp.createTempSync('s6-');
    model = _Model();
    open();
    await service.executeChange(createWork());
    model.run = (c) => [
      for (final word in [
        '拆信',
        '证词',
        '火灾',
        '转述',
        '封路',
        '调查',
        '跟踪',
        '改道',
        '笔迹',
        '等待',
        '获知',
        '钥匙',
      ])
        if (c.body.contains(word))
          event(
            word,
            start: c.body.indexOf(word),
            subject: ['拆信', '证词'].contains(word) ? '姓名' : word,
            property: '状态',
            value: ['拆信', '证词'].contains(word) ? '知道' : word,
          ),
    ]..sort((a, b) => a.evidence.start.compareTo(b.evidence.start));
  });
  tearDown(() {
    db.close();
    root.deleteSync(recursive: true);
  });
  LibraryCommand req(String op, [Json j = const {}]) => command(
    'req-${++seq}',
    db.revision,
    op,
    j,
    target: CommandTarget.work(w),
  );
  Future<Json> act(String op, [Json j = const {}]) =>
      service.executeChange(req(op, j));
  Future<void> edit(int n, String body) async {
    await act('saveChapter', {'chapterId': 'c$n', 'body': body});
  }

  Future<void> seed(List<String> chapters) async {
    for (final (i, text) in chapters.indexed) {
      await act('createChapter', {
        'chapterId': 'c${i + 1}',
        'title': '第${i + 1}章',
      });
      await edit(i + 1, text);
    }
    await act('rebuildMemory');
    model.calls.clear();
  }

  Json page([String? trial]) => db.impacts(w, trial: trial);
  Json find(String quote) =>
      (page()['events'] as List).firstWhere((v) => v['text'] == quote);
  Json p(
    int n,
    String version,
    List<String> outcomes, {
    String? point,
    List<String> deps = const [],
  }) => {
    ...plan(
      version,
      point: point ?? version,
      first: n,
      last: n,
      outcomes: outcomes,
    ),
    'title': outcomes.join('、'),
    'dependencies': deps,
  };
  Future<void> choose(Json item) async {
    await act('savePlan', item);
    await act('choosePlan', {'version': item['version']});
  }

  Future<void> condition(
    String from,
    String to, {
    String mode = 'present',
    String type = 'cause',
  }) async {
    final anchor = to.startsWith('plan:') ? to : find(to)['anchor'];
    await act('addCondition', {
      'target': anchor,
      'mode': mode,
      'type': type,
      'source': mode == 'outcome'
          ? from
          : find(from)[mode == 'via' ? 'proof' : 'fact'],
    });
  }

  Future<void> verify() async {
    for (final c in page()['chapters']) {
      await act('verifyDependencies', {'node': c['node']});
    }
  }

  List<int> pending() => [
    for (final c in page()['chapters'])
      if (c['review'] == 1) c['number'],
  ];
  Matcher code(String s) =>
      throwsA(isA<LibraryFailure>().having((e) => e.code, 'code', s));
  Future<void> twoLines({String witness = ''}) async {
    await seed(['收到信', '拆信。火灾。', '$witness转述。封路。', '调查。', '跟踪。', '改道。']);
    await choose(p(8, 'meet', ['相遇']));
    await choose(p(10, 'fight', ['交锋'], deps: ['meet']));
    for (final (a, b) in [
      ('拆信', '转述'),
      ('转述', '调查'),
      ('调查', '跟踪'),
      ('火灾', '封路'),
      ('封路', '改道'),
      ('调查', 'plan:meet'),
      ('改道', 'plan:meet'),
    ]) {
      await condition(a, b);
    }
    await verify();
  }

  test('切换记忆参数保留三处未决复查、有效节点和旧提取来源', () async {
    await twoLines();
    await edit(2, '明日再看。火灾。');
    final run = req('rebuildMemory');
    await service.executeChange(run);
    final before = page();
    final heads = (await db.load()).work(w).currentHeads;
    final nodes = sql
        .select('SELECT * FROM active_nodes WHERE work=? ORDER BY number', [w])
        .map((r) => {...r})
        .toList();
    final binding = db.actionBinding(run.requestId)!;
    final details = db.bindingDetails(binding, work: w);
    expect(details['attempts'].single['target'], 'chapter-2');
    expect(details['skips'], isNotEmpty);
    for (final skip in details['skips']) {
      final original = db.productOrigin(w, 'memory', skip['origin']);
      expect(original, isNotNull);
      expect(original!['binding'], isNot(binding));
    }
    db.changeSettings(
      SettingsChange.fromJson({
        'action': 'setWork',
        'requestId': 'tune-memory',
        'expectedConfigRevision': 0,
        'work': w,
        'overrides': {
          'roles': {
            'memory': {'temperature': 0.2},
          },
        },
      }),
      model,
    );
    db.close();
    open();
    expect(pending(), [3, 4, 5]);
    expect(page(), before);
    expect((await db.load()).work(w).currentHeads, heads);
    expect(
      sql
          .select('SELECT * FROM active_nodes WHERE work=? ORDER BY number', [
            w,
          ])
          .map((r) => {...r})
          .toList(),
      nodes,
    );
    expect(db.bindingDetails(binding, work: w), details);
    expect(model.calls.map((c) => c.number), [2]);
  });

  test('双线汇合：保存零调用，只重提第2章，三处复查和两项规划保留路径，逐项处理不改其他正文', () async {
    await twoLines();
    final old = (await db.load()).work(w).currentHeads;
    await edit(2, '明日再看。火灾。');
    expect(model.calls, isEmpty);
    expect(db.covered(w), 1);
    expect(page()['changes'].first['targets'], contains('plan:fight'));
    final run = req('rebuildMemory');
    await service.executeChange(run);
    expect(model.calls.map((c) => c.number), [2]);
    expect(pending(), [3, 4, 5]);
    final report = page();
    final checks = report['plans'].first['checks'] as List;
    expect(checks.map((r) => r['status']), unorderedEquals(['met', 'missing']));
    expect(report['plans'].last['status'], 'missing');
    expect(report['reviews'].last['checks'].single['paths'].single.length, 4);
    expect(report['reviews'].map((r) => r['event']['text']).toList(), [
      '转述',
      '调查',
      '跟踪',
    ]);
    expect((await service.executeChange(run))['reused'], true);
    expect(page()['reviews'], hasLength(3));
    await expectLater(
      act('confirmReview', {'chapterId': 'c3'}),
      code('review_required'),
    );
    await act('resolveImpact', {
      'id': report['reviews'].first['id'],
      'reason': '保留不可靠叙述',
    });
    expect(pending(), [4, 5]);
    final heads = (await db.load()).work(w).currentHeads;
    for (final id in old.keys.where((k) => k != 'c2')) {
      expect(heads[id], old[id]);
    }
    db.close();
    open();
    expect(page()['reviews'], hasLength(2));
  });
  test('独立证词保持事实身份，特定途径仍失效，后来的证词不能倒灌', () async {
    await twoLines(witness: '证词。');
    final id = find('拆信')['fact'];
    expect(find('证词')['fact'], id);
    await condition('拆信', '跟踪', mode: 'via');
    await verify();
    await edit(2, '明日再看。火灾。');
    await act('rebuildMemory');
    expect(pending(), [5]);
    expect(page()['reviews'].single['checks'].single['mode'], 'via');
    expect(page()['plans'].first['status'], 'met');
    expect(db.stateAt(w, 2).values.any((v) => v['subject'] == '姓名'), false);
    expect(db.stateAt(w, 3).values.any((v) => v['subject'] == '姓名'), true);
    expect(find('证词')['fact'], id);
    await edit(3, '转述。证词。封路。');
    await act('rebuildMemory');
    expect(pending(), contains(3));
  });
  test('字词校正重定位引文，无需无关复查或重提；新增提前获知识别否定条件', () async {
    await seed(['木们。拆信。', '等待。', '获知。']);
    await condition('获知', '等待', mode: 'absent', type: 'knowledge');
    await verify();
    await edit(1, '🚢木门。拆信。');
    await act('rebuildMemory');
    expect(model.calls.map((v) => v.number), [1]);
    expect(find('拆信')['start'], 5);
    expect(pending(), isEmpty);
    expect(page()['changes'].first['result']['relocated'], hasLength(1));
    await edit(1, '拆信。获知。');
    await act('rebuildMemory');
    expect(pending(), [2]);
    expect(page()['reviews'].single['reason'], contains('提前'));
  });
  test('独立18章样例只列5、12、18，删除一条依赖后扩大核对', () async {
    await seed([
      for (var n = 1; n <= 18; n++)
        const {3: '拆信', 5: '转述', 12: '跟踪', 18: '调查'}[n] ?? '环境',
    ]);
    await condition('拆信', '转述');
    await condition('拆信', '跟踪');
    await condition('转述', '调查');
    await verify();
    await edit(3, '没有打开');
    await act('rebuildMemory');
    expect(pending(), [5, 12, 18]);
    expect(model.calls, hasLength(1));
    final edge = page()['conditions'].first;
    await act('removeCondition', {'id': edge['id']});
    await edit(3, '拆信');
    await act('rebuildMemory');
    expect(
      (page()['reviews'] as List).any(
        (r) => r['number'] == 5 && r['reason'].contains('缺少完整依赖'),
      ),
      true,
    );
  });
  test('师父假死试算与显式切换：复仇依赖认知，重逢缺少原前提，建议只读', () async {
    await seed(List.filled(20, '环境'));
    await choose(p(25, 'hint', ['伏笔']));
    await choose(p(28, 'help', ['协助者']));
    await choose(p(30, 'dead', ['死亡', '主角相信死亡'], point: 'teacher'));
    await choose(p(35, 'revenge', ['复仇'], deps: ['dead']));
    await choose(p(60, 'return', ['重逢'], deps: ['dead']));
    await act(
      'savePlan',
      p(30, 'fake', ['假死', '主角相信死亡'], point: 'teacher', deps: ['hint', 'help']),
    );
    final before = (await db.load()).work(w).toJson();
    final memory = db.index()['works'].single['memoryId'];
    final old = (page()['plans'] as List).firstWhere(
      (p) => p['version'] == 'dead',
    );
    await condition(
      old['outcomes'].last['id'],
      'plan:revenge',
      mode: 'outcome',
    );
    final rev = db.revision, selected = page();
    int attempts() =>
        sql.select('SELECT count(*) AS n FROM model_attempts').single['n'];
    final count = attempts();
    final trial = page('fake');
    expect(trial['related'].map((p) => p['first']).toList(), [
      25,
      28,
      30,
      35,
      60,
    ]);
    expect(
      (trial['versions'] as List).singleWhere(
        (e) => e['plan']['version'] == 'fake',
      )['selected'],
      false,
    );
    expect(page(), selected);
    expect(attempts(), count);
    final motive = trial['related'][3]['checks'].single;
    expect(motive['label'], '主角相信死亡');
    expect(motive['status'], 'planned');
    final missing = trial['related'][4]['checks'].where(
      (c) => c['status'] == 'missing',
    );
    expect(missing.single['label'], '死亡');
    Future<Json> advise() =>
        db.impactAdvice(w, rev, 30, 'fake', model, requestId: 'teacher-advice');
    final audit = await advise();
    expect(audit['input']['original'].single['version'], 'dead');
    expect(trial['related'][3]['status'], 'planned');
    expect(trial['related'][4]['status'], 'missing');
    expect(await advise(), {...audit, 'replayed': true});
    final calls = db.bindingDetails(audit['bindingId'], work: w)['attempts'];
    expect(calls.single['role'], 'impactAdvice');
    expect(attempts(), count + 1);
    expect(page(), selected);
    expect(selected['plans'][2]['version'], 'dead');
    await act('choosePlan', {'version': 'fake'});
    db.close();
    open();
    final active = page();
    expect(active['plans'][2]['version'], 'fake');
    expect(active['plans'], trial['related']);
    expect(active['conditions'], selected['conditions']);
    expect(active['events'], selected['events']);
    expect(active['chapters'], selected['chapters']);
    expect((await db.load()).work(w).toJson(), before);
    expect(db.index()['works'].single['memoryId'], memory);
    expect(attempts(), count + 1);
    expect(model.calls, isEmpty);
  });
  test('远期缺口不阻断本章，必要条件同时保护生成和接受', () async {
    await seed(['钥匙']);
    await choose(p(30, 'far', ['远期']));
    await condition('钥匙', 'plan:far', mode: 'absent');
    await choose(p(2, 'next', ['开门']));
    await act('proposeChapter', {'instruction': '继续'});
    final proposal = 'proposal-${db.revision}';
    await condition('钥匙', 'plan:next', mode: 'absent');
    expect(db.index()['works'].single['blockers'], hasLength(1));
    await expectLater(
      act('proposeChapter', {'instruction': '继续'}),
      code('premise_missing'),
    );
    await expectLater(
      act('acceptProposal', {'proposalId': proposal}),
      code('premise_missing'),
    );
    await act('rejectProposal', {'proposalId': proposal});
    await act('createChapter', {'chapterId': 'c2', 'title': '手写'});
  });
  test('候选需要作者决定，重提不移除作者规则，迟到报告被拒绝', () async {
    model.run = (c) => [
      event(
        c.body,
        subject: c.body,
        dependencies: c.number == 2 ? [c.previousId!] : [],
      ),
    ];
    await seed(['获知', '转述']);
    final candidate = page()['conditions'].single;
    expect(candidate['status'], 'candidate');
    await act('decideCondition', {'id': candidate['id'], 'accept': false});
    await condition('获知', '转述', type: 'knowledge');
    await act('reextractMemory', {'number': 1});
    expect(page()['conditions'].single['origin'], 'author');
    model.wait = Completer<void>();
    final late = db.impactAdvice(w, db.revision, 1, null, model);
    await edit(1, '没有打开');
    model.wait!.complete();
    await expectLater(late, code('version_conflict'));
  });
  test('影响报告可通过本机 HTTP 回看，越权关系不写入', () async {
    await seed(['拆信', '转述']);
    await expectLater(
      act('addCondition', {
        'target': find('转述')['anchor'],
        'mode': 'present',
        'source': 'other',
        'type': 'knowledge',
      }),
      throwsFormatException,
    );
    db.close();
    final server = await LibraryAgentProcess.start(root, fixture: true);
    try {
      final result = await server.request('/v3/impact?work=$w');
      expect(result.$1, 200);
      expect(result.$2['events'], hasLength(2));
      final analysis = await server.request(
        '/v3/impact-advice',
        body: {
          'work': w,
          'number': 1,
          'trial': null,
          'revision': result.$2['revision'],
        },
      );
      expect(analysis.$1, 200);
      expect(analysis.$2['advice'], contains('演示'));
      final events = result.$2['events'] as List;
      final link = command('via-http', result.$2['revision'], 'addCondition', {
        'target': events.last['anchor'],
        'source': events.first['proof'],
        'type': 'knowledge',
        'mode': 'via',
      }, target: CommandTarget.work(w)).toV3();
      final saved = await server.request('/v3/action', body: link);
      expect(saved.$1, 200, reason: saved.$2.toString());
      final again = await server.request('/v3/action', body: link);
      expect(again.$2['reused'], true);
      final updated = await server.request('/v3/impact?work=$w');
      expect(updated.$2['conditions'].single['origin'], 'author');
    } finally {
      await server.stop();
      open();
    }
  });

  test('修订或恢复不抹掉未决项，补建后可按最新版本逐条结案', () async {
    await twoLines();
    final original = find('拆信')['version'];
    await edit(2, '火灾');
    await expectLater(
      act('confirmReview', {'chapterId': 'c3'}),
      code('review_required'),
    );
    await act('rebuildMemory');
    final r = page()['reviews'].first;
    expect(db.inspectPoint(w, 3, subject: '转述')['facts'], isEmpty);
    expect(db.inspectPoint(w, 3, subject: '封路')['facts'], hasLength(1));
    await act('restoreVersion', {'chapterId': 'c2', 'versionId': original});
    expect(db.covered(w), 6);
    expect(page()['reviews'].first['id'], r['id']);
    await expectLater(
      act('proposeChapter', {'instruction': '继续'}),
      code('review_required'),
    );
    await edit(3, '证词。转述。封路。');
    final payload = {'id': r['id'], 'reason': '已补证词'};
    await expectLater(act('resolveImpact', payload), code('memory_stale'));
    await act('rebuildMemory');
    expect(page()['reviews'].first['current'], isNot(r['version']));
    await act('resolveImpact', payload);
    expect(pending(), isNot(contains(3)));
    expect(pending(), containsAll([4, 5]));
  });
  test('重提中断后重启从缺口继续，破损索引不能证明安全', () async {
    await seed(['拆信', '转述', '火灾']);
    await condition('拆信', '转述');
    await verify();
    sql.execute('DELETE FROM impact_proofs WHERE work=? AND node=?', [
      w,
      find('转述')['node'],
    ]);
    final original = model.run;
    model.run = (c) {
      if (c.number == 2) throw StateError('断开');
      return original(c);
    };
    await edit(1, '未开启');
    final run = req('rebuildMemory');
    await expectLater(service.executeChange(run), code('model_failed'));
    expect(db.covered(w), 1);
    db.close();
    open();
    model.run = original;
    await service.executeChange(run);
    expect(model.calls.map((c) => c.number), [1, 2, 2]);
    expect(pending(), [2]);
    expect(
      (page()['reviews'] as List).any((r) => r['reason'].contains('引文索引')),
      true,
    );
    expect(page()['reviews'], hasLength(2));
    await service.executeChange(run);
    expect(page()['reviews'], hasLength(2));
  });
  test('没有可比事实时明确要求人工核对，重提同版不能清空复查', () async {
    await seed(['旧环境', '转述']);
    await edit(1, '新环境');
    await act('rebuildMemory');
    expect(pending(), [1, 2]);
    expect(page()['reviews'].first['reason'], contains('缺少可比对'));
    await act('reextractMemory', {'number': 1});
    expect(pending(), [1, 2]);
  });
  test('已经满足的本章约束变更也要重新核对旧提案来源', () async {
    await seed(['钥匙']);
    await choose(p(2, 'open', ['开门']));
    await act('proposeChapter', {'instruction': '继续'});
    final id = 'proposal-${db.revision}';
    await condition('钥匙', 'plan:open');
    expect(db.nextBlockers(w), isEmpty);
    await expectLater(
      act('acceptProposal', {'proposalId': id}),
      code('version_conflict'),
    );
  });

  test('提取器忽略引文前的否定字时，标记原句并沿依赖扩大复查', () async {
    await seed(['林舟拆信。', '转述']);
    await condition('拆信', '转述');
    await verify();
    await edit(1, '林舟未拆信。');
    await act('rebuildMemory');
    expect(pending(), [1, 2]);
    expect(page()['reviews'].first['reason'], contains('否定'));
    expect(db.inspectPoint(w, 2, subject: '姓名')['facts'], isEmpty);
  });
  test('刚指定的否定条件立即检查已写段落，并汇总同一事件的不同原因', () async {
    await seed(['钥匙。火灾。', '等待', '调查']);
    await condition('等待', '调查');
    await condition('钥匙', '等待', mode: 'absent');
    await condition('火灾', '等待', mode: 'absent');
    expect(pending(), [2, 3]);
    expect(page()['reviews'], hasLength(2));
    expect(page()['reviews'].first['checks'], hasLength(2));
    expect(page()['reviews'].last['checks'].single['paths'], hasLength(2));
  });

  test('同一事实撤销后重新取得，旧途径不复活，较晚的变化不改早期规划判断', () async {
    model.run = (c) => [
      event(
        c.body,
        subject: '林舟',
        property: '持有',
        value: '钥匙',
        operation: c.number == 2 ? 'remove' : 'set',
      ),
    ];
    await seed(['取得', '归还', '找回']);
    await choose(p(2, 'early', ['进门']));
    await choose(p(3, 'middle', ['进门']));
    await choose(p(4, 'late', ['进门']));
    await condition('取得', 'plan:early');
    await condition('取得', 'plan:middle');
    await condition('取得', 'plan:late');
    await condition('取得', 'plan:late', mode: 'via');
    final plans = page()['plans'];
    expect(plans[0]['status'], 'met');
    expect(plans[1]['status'], 'missing');
    final checks = plans[2]['checks'] as List;
    expect(
      checks.singleWhere((c) => c['mode'] == 'present')['support']['text'],
      '找回',
    );
    expect(checks.singleWhere((c) => c['mode'] == 'via')['status'], 'missing');
  });
  test('旧库升级回填历史证据，识别经作者核实的候选关系', () async {
    model.run = (c) => [
      event(
        c.body,
        subject: c.body,
        dependencies: c.number == 2 ? [c.previousId!] : [],
      ),
    ];
    await seed(['证词', '转述']);
    final initial = find('证词')['fact'];
    sql.execute('DROP TABLE impact_proofs');
    sql.execute('DROP TABLE impact_rules');
    db.close();
    open();
    expect(find('证词')['fact'], initial);
    final edge = page()['conditions'].single;
    await act('decideCondition', {'id': edge['id'], 'accept': true});
    await verify();
    expect(page()['conditions'].single['origin'], 'evidence');
    await act('reextractMemory', {'number': 1});
    expect(page()['conditions'].single['origin'], 'evidence');
    expect(pending(), isEmpty);
  });
}
