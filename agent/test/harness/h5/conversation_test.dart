import 'dart:async';
import 'dart:convert';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_agent/src/harness/author_fixture.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';
import '../../story_test.dart' show RecordingModel, event, plan;
import '../../support/library_commands.dart';
import '../h4/transactions_test.dart' show seed, w;

void main() {
  late AuthorSite site;
  late SqliteLibrary db;
  final calls = <Json>[];
  var fixture = authorFixture;
  setUp(() async {
    site = AuthorSite.create();
    calls.clear();
    fixture = authorFixture;
    db = site.open(
      fixture: (j) async {
        calls.add(j);
        return fixture(j);
      },
    );
    await seed(db);
  });
  tearDown(() => db.close());
  Json goal([String id = 'g']) =>
      db.authorView(w)['goals'].firstWhere((g) => g['id'] == id);
  Json session([String id = 'g']) => goal(id)['sessions'].first;
  Json log([String id = 'g']) => session(id)['log'];
  AuthorRequest req(String op, String id, [Json data = const {}]) =>
      AuthorRequest.fromJson({
        'id': id,
        'work': w,
        'revision': db.revision,
        'op': op,
        if (op == 'start') ...{
          'chapter': 'c2',
          'version': 'version-5',
          'start': 2,
          'end': 11,
        } else ...{
          'root': 'g',
          'control': 1,
        },
        ...data,
      });
  Future<Json> start(
    String text, {
    String id = 'g',
    List<String> grants = const ['edit', 'delegate', 'read', 'draft'],
    String? observer,
    bool background = false,
  }) => db.author(
    req('start', id, {'text': text, 'grants': grants, 'observer': ?observer}),
    background: background,
  );
  Future<Json> act(String op, Json fields) => LibraryService(db).executeChange(
    command(
      'act-${db.revision}',
      db.revision,
      op,
      fields,
      target: CommandTarget.work(w),
    ),
  );
  Future<void> settled() async {
    for (var n = 0; n < 400; n++) {
      if (session()['settling'] != true && session()['state'] != 'running') {
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    fail('未结算');
  }

  test('同题异证据改判，改述同一问题不改变依据，无关方法不加载', () async {
    const q = '查证伏笔，判断是否泄露身份，给出建议';
    await start(q);
    expect(log()['text'], contains('唯一'));
    expect(log()['actions'], ['skill', 'read']);
    expect(log()['cited'].single['id'], 'c1');
    await act('saveChapter', {'chapterId': 'c1', 'body': '两短一长，大家平时都这么敲。'});
    await start(q, id: 'other');
    await start('请查证，给我建议', id: 'again');
    expect(log('other')['text'], contains('多人'));
    expect(log('other')['text'], log('again')['text']);
    expect(log('again')['actions'], ['read']);
    expect(log('other')['cited'], log('again')['cited']);
    expect(log()['cited'], isNot(log('other')['cited']));
    expect(goal()['drafts'], isEmpty);
  });
  test('询问不消耗新请求，原会话回答携带上轮问题，重复提交无追加派发', () async {
    await start('先问');
    final a = req('wake', 'reply', {'session': 'g', 'text': '只留风声'});
    expect(session()['state'], 'waiting');
    final question = log()['text'];
    final one = await db.author(a);
    expect(await db.author(a), one);
    expect(calls, hasLength(2));
    expect(calls.last['history'].first['decision']['text'], question);
    expect(calls.last['history'].last['author'], '只留风声');
    expect(goal()['sessions'], hasLength(1));
    expect(session()['state'], 'answered');
    db.close();
    db = site.open();
    expect(log()['dialog'], hasLength(3));
    expect(await db.author(a), one);
  });
  test('失败显式原输入重试，拒绝更改后继续', () async {
    fixture = (j) async =>
        calls.length == 1 ? {'fixtureStatus': 429} : authorFixture(j);
    await start('只缩句');
    expect(session()['state'], 'retryable', reason: log().toString());
    await db.author(req('resume', 'resume', {'session': 'g'}));
    expect(calls, hasLength(2));
    expect(calls.first, calls.last);
    final attempts = log()['attempts'];
    expect(attempts.first['wire'], attempts.last['wire']);
    expect(attempts.first['id'], isNot(attempts.last['id']));
    expect(goal()['drafts'], hasLength(1));
    await start('先问', id: 'next');
    await act('saveChapter', {'chapterId': 'c1', 'body': '改变依据'});
    await expectLater(
      db.author(
        req('wake', 'old', {'root': 'next', 'session': 'next', 'text': '继续'}),
      ),
      throwsA(isA<LibraryFailure>()),
    );
  });

  for (final op in ['stop', 'revoke', 'correct']) {
    test('受理先回，$op 在途切断旧尝试，迟到结果仅结算', () async {
      final release = Completer<void>(), sent = Completer<void>();
      fixture = (j) async {
        if (j['goal'] == '旧目标') {
          sent.complete();
          await release.future;
          return {'kind': 'tool', 'name': 'read', 'args': j['catalog'].first};
        }
        return authorFixture(j);
      };
      final r = await start('旧目标', background: true);
      expect(r['session'], 'g');
      await sent.future;
      final cmd = req(op, 'control', {if (op == 'correct') 'text': '只缩句'});
      await db.author(cmd);
      release.complete();
      Json old() => goal()['sessions'].last;
      while (old()['settling'] == true) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(old()['state'], 'cancelled');
      expect(old()['log']['known'], 120);
      expect(calls.where((j) => j['goal'] == '旧目标'), hasLength(1));
      expect(
        (goal()['drafts'] as List).every((d) => d['session'] == 'control'),
        true,
      );
      expect(goal()['drafts'], hasLength(op == 'correct' ? 1 : 0));
    });
  }
  for (final reverse in [true, false]) {
    test('双初读交换到达顺序 reverse=$reverse，逐份报告保留取舍', () async {
      final readers = [Completer<void>(), Completer<void>()];
      final ready = Completer<void>();
      var index = 0;
      fixture = (j) async {
        if (j['selection']['version'] == 'visible' && j['history'].isEmpty) {
          final i = index++;
          if (i == 1) ready.complete();
          await readers[i].future;
        }
        return authorFixture(j);
      };
      await start('双盲读', background: true);
      await ready.future;
      expect(session()['children'], hasLength(2));
      readers[reverse ? 1 : 0].complete();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      readers[reverse ? 0 : 1].complete();
      await settled();
      final reports = goal()['drafts'].single['reports'] as List;
      expect(reports.map((r) => r['run']).toSet(), hasLength(2));
      expect(
        reports.every(
          (r) => r['use']['reason'].isNotEmpty && r['use']['adopt'] == false,
        ),
        true,
      );
      expect(log()['attempts'], hasLength(9));
    });
  }
  test('只取消一项在途调查，兄弟继续，迟到不交付', () async {
    final ready = Completer<void>(), release = Completer<void>();
    var index = 0;
    fixture = (j) async {
      if (j['selection']['version'] == 'visible' && j['history'].isEmpty) {
        if (++index == 2) ready.complete();
        await release.future;
      }
      return authorFixture(j);
    };
    await start('双盲读', background: true);
    await ready.future;
    final run = session()['children'].first['run'];
    final q = req('cancelChild', 'cancel', {'session': 'g', 'run': run});
    final r = await db.author(q);
    expect(await db.author(q), r);
    expect(session()['children'], hasLength(1));
    release.complete();
    await settled();
    expect(session()['state'], 'waiting');
    expect(log()['observations'], hasLength(1));
    expect(log()['reports'].single['run'], isNot(run));
    expect(log()['attempts'], hasLength(8));
    expect(log()['unknown'], 0);
    expect(goal()['drafts'], isEmpty);
  });
  test('模拟策略伪造引用、采纳关系或越权交稿均被宿主拒绝', () async {
    for (final kind in ['ref', 'report', 'edit']) {
      fixture = (j) async => {
        'kind': kind == 'edit' ? 'replace' : 'answer',
        'text': '虚构',
        'refs': [if (kind == 'ref') 'absent'],
        if (kind == 'report')
          'uses': [
            {'run': 'absent', 'adopt': true, 'reason': '没有该报告'},
          ],
      };
      await start('只问', id: kind, grants: []);
      expect(session(kind)['state'], 'failed');
      expect(goal(kind)['drafts'], isEmpty);
    }
  });
  test('未授权转交时不能把查到的前章塞入子问题或停止条件', () async {
    fixture = (j) async {
      final history = j['history'] as List;
      if (history.isEmpty) {
        return {'kind': 'tool', 'name': 'read', 'args': j['catalog'].first};
      }
      if (history.length == 1) {
        final quote = history.first['observation']['matches'].first['quote'];
        return {
          'kind': 'delegate',
          'name': 'spawn',
          'args': {
            'key': 'a',
            'mode': 'scoped',
            'question': quote,
            'stop': quote,
            'purpose': '核对',
            'refs': [],
            'deliverable': 'observation',
            'until': j['until'],
          },
        };
      }
      return {'kind': 'ask', 'text': '缺少授权'};
    };
    await start('临时调查');
    expect(calls.last['history'].last['observation']['gap'], 'privateMaterial');
    expect(log()['children'], isEmpty);
  });
  test('生效记忆按观察人查证，视角模式不传前章、全知资料或其他人私有状态', () async {
    final model = RecordingModel()
      ..run = (c) => [event(c.body, observer: '阿澄', value: '隐约认出')];
    await LibraryService(db, model: model).executeChange(
      command(
        'mem',
        db.revision,
        'rebuildMemory',
        {},
        target: CommandTarget.work(w),
      ),
    );
    for (final who in ['阿澄', '阿青']) {
      await start(
        '记忆：认出',
        id: who,
        observer: who,
        grants: ['memory', 'read', 'reference'],
      );
      expect(session(who)['grants'], ['memory']);
    }
    expect(log('阿澄')['text'], contains('隐约认出'));
    expect(log('阿青')['result'], 'ask');
    expect(
      jsonEncode(calls.where((j) => j['observer'] == '阿青').toList()),
      isNot(contains('隐约认出')),
    );
    await act('saveChapter', {'chapterId': 'c1', 'body': '新版本'});
    await start('记忆：认出', observer: '阿澄', grants: ['memory']);
    expect(log()['result'], 'ask');
  });
  test('仅已采用资料和当前选定计划可查，换版后稿件失效', () async {
    final svc = LibraryService(db);
    await svc.executeChange(createLibrary(db.revision));
    await svc.executeChange(saveDocument(db.revision, body: '城门有铜扣'));
    await svc.executeChange(
      saveDocument(
        db.revision,
        requestId: 'v2',
        versionId: 'v2',
        previous: 'v1',
        body: '城门有银扣',
      ),
    );
    Future<void> link(String v) async {
      await act('setKnowledgeLinks', {
        'links': [
          {
            'libraryId': 'library-a',
            'versions': {'doc-a': v},
          },
        ],
      });
    }

    await link('v1');
    await act('savePlan', plan('night', first: 2, last: 2, outcomes: ['等候黎明']));
    await act('choosePlan', {'version': 'night'});
    await start('资料：城门', grants: ['reference']);
    expect(log()['text'], '城门有铜扣');
    expect(log()['sources'].single['source'], 'document');
    await start('规划：黎明', id: 'plan', grants: ['reference']);
    expect(log('plan')['sources'].single['source'], 'plan');
    await start('资料：城门', id: 'write', grants: ['reference', 'edit']);
    expect(goal('write')['drafts'].single['valid'], true);
    await link('v2');
    expect(goal('write')['drafts'].single['valid'], false);
    expect(jsonEncode(calls), isNot(contains('银扣')));
  });
  test('隐藏词含双引号，目标和生成结果均按原始字符串拦截', () async {
    const secret = '代号"北城"';
    await act('savePlan', {
      ...plan('x', first: 4, last: 4),
      'conceal': [secret],
    });
    await act('choosePlan', {'version': 'x'});
    await expectLater(start('请盲读$secret'), throwsA(isA<LibraryFailure>()));
    expect(calls, isEmpty);
    fixture = (j) async => {'kind': 'answer', 'text': secret, 'refs': []};
    await start('请回答');
    expect(log()['text'], isNull);
    expect(session()['state'], 'failed');
  });
  test('临时问题可在同一入口自由提出，子级真读前章，逐稿记录转交与实际引用', () async {
    fixture = (j) async {
      final List history = j['history'];
      if (history.isEmpty) {
        return {'kind': 'tool', 'name': 'read', 'args': j['catalog'].first};
      }
      if (j['goal'] == '倒过来写一次') {
        if (history.length == 1) {
          return {'kind': 'tool', 'name': 'read', 'args': j['catalog'].first};
        }
        return {
          'kind': 'replace',
          'text': '她等着第四声。',
          'refs': [history.last['observation']['matches'].first['ref']],
        };
      }
      if (history.length == 1) {
        return {
          'kind': 'delegate',
          'name': 'spawn',
          'args': {
            'key': 'temporary',
            'mode': 'scoped',
            'question': '倒过来写一次',
            'stop': '一个动作',
            'purpose': '对照',
            'refs': [history.first['observation']['matches'].first['ref']],
            'deliverable': 'draft',
            'until': j['until'],
          },
        };
      }
      final run = history[1]['observation']['run'];
      if (history.length == 2) {
        return {
          'kind': 'delegate',
          'name': 'wait',
          'args': {'key': 'get', 'run': run},
        };
      }
      return {
        'kind': 'replace',
        'text': '她等着。',
        'refs': [
          history.last['observation']['report']['evidence'].first['ref'],
        ],
        'uses': [
          {'run': run, 'adopt': true, 'reason': '保留等待，省略次数。'},
        ],
      };
    };
    await start(
      '让注意力落在她身上',
      grants: ['edit', 'read', 'delegate', 'draft', 'share'],
    );
    final drafts = goal()['drafts'];
    expect(drafts, hasLength(2));
    expect(drafts.last['received'].single['version'], 'version-3');
    expect(drafts.last['cited'].single['version'], 'version-3');
    expect(drafts.first['reports'].single['cited'], true);
    expect(drafts.first['reports'].single['use']['adopt'], true);
    expect(drafts.last['reports'], isEmpty);
    expect(drafts.first['valid'], true);
  });
}
