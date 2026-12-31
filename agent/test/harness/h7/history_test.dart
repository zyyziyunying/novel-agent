import 'dart:convert';
import 'dart:io';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_agent/src/harness/protocol.dart' show digest;
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';
import '../../../tool/h7_retrieval_fixture.dart';
import '../../support/library_commands.dart';
import '../h2/scenario.dart' show spawn;

void main() {
  late SqliteLibrary db;
  late Database sql;
  late AuthorSite site;
  late Future<Json> Function(Json) fixture;
  final calls = <Json>[];
  final query = HistoryQuery('陈默', subject: '陈默', property: '船夫');
  HistoryPage find({AuthorRequest? request, HistoryScope? scope}) =>
      db.locateHistory(
        request ?? historyRequest(db),
        query,
        scope: scope ?? historical(),
      );
  Json goal() => db.authorView(book)['goals'].single;
  AuthorRequest control(String op, [Json fields = const {}]) =>
      AuthorRequest.fromJson({
        'work': book,
        'id': op,
        'op': op,
        'revision': db.revision,
        'control': 1,
        'root': 'g',
        ...fields,
      });
  Future<Json> register() => db.author(
    control('register', {'round': 1, 'draft': goal()['drafts'].single['id']}),
  );
  Future<Json> accept(Json r) => LibraryService(db).executeChange(
    command('decide', db.revision, 'acceptProposal', {
      'proposalId': r['proposal'],
    }, target: CommandTarget.work(book)),
  );
  Future<Json> run() =>
      db.author(historyRequest(db), history: find().select([0]));
  final rejected = throwsA(isA<LibraryFailure>());
  setUp(() {
    calls.clear();
    site = AuthorSite.create();
    fixture = (j) async {
      final List h = j['history'];
      if (h.isEmpty) {
        return {'kind': 'tool', 'name': 'read', 'args': j['catalog'].first};
      }
      return {
        'kind': 'replace',
        'text': '她',
        'refs': [h.first['observation']['matches'].single['ref']],
      };
    };
    db = site.open(
      onOpen: (d) => sql = d,
      fixture: (j) {
        calls.add(j);
        return fixture(j);
      },
    );
    buildFerry(sql);
  });
  tearDown(() {
    db.close();
    Directory('.local/${site.token}').deleteSync(recursive: true);
  });
  test('授权默认关闭，原权限、命令、人物、作品和截止点共同约束', () {
    expect(
      db.locateHistory(historyRequest(db), query).status,
      HistoryStatus.denied,
    );
    for (final q in [
      historyRequest(db, observer: '林舟'),
      historyRequest(db, text: '不要查证'),
      historyRequest(db, rights: ['edit']),
    ]) {
      expect(find(request: q).status, HistoryStatus.denied);
    }
    expect(find(scope: historical(until: 101)).status, HistoryStatus.denied);
    expect(
      find(
        scope: HistoryScope(
          work: 'other',
          first: 1,
          last: 1,
          until: 1,
          kind: HistoryKind.prose,
        ),
      ).status,
      HistoryStatus.denied,
    );
    expect(find(scope: historical(first: 11)).locations, isEmpty);
    expect(find(scope: historical(until: 1)).status, HistoryStatus.unavailable);
    expect(() => historical(last: 1001), throwsFormatException);
    expect(
      () => AuthorRequest.fromJson({...historyRequest(db).data, 'history': {}}),
      throwsFormatException,
    );
  });
  test('只给定位不能回读，返回副本不可改写，按请求绑定，关闭后失效', () async {
    final p = find(scope: historical(read: false));
    expect(p.locations, hasLength(5));
    expect(jsonEncode(p.view), isNot(contains('船夫')));
    expect(() => p.select([0]), rejected);
    final page = find();
    page.locations.first['end'] = 5000;
    expect(() => page.select([0, 0]), rejected);
    final pick = page.select([0]);
    expect(pick.read().single['end'], 384);
    await expectLater(
      db.author(historyRequest(db, id: 'other'), history: pick),
      rejected,
    );
    page.close();
    expect(pick.read, rejected);
    await expectLater(db.author(historyRequest(db), history: pick), rejected);
  });
  test('分别限制扫描、定位、读取、批次和数量，区分无命中与无证据', () {
    final q = historyRequest(db);
    for (final p in [
      db.locateHistory(q, query, scope: historical(), scanUnits: 32),
      db.locateHistory(q, query, scope: historical(), returnUnits: 40),
      db.locateHistory(q, query, scope: historical(), readUnits: 383),
    ]) {
      expect(p.status, HistoryStatus.budget);
      expect(p.locations, isEmpty);
    }
    expect(
      () => db.locateHistory(q, query, scope: historical(), top: 6),
      throwsFormatException,
    );
    final small = db.locateHistory(
      q,
      query,
      scope: historical(),
      readUnits: 400,
      top: 2,
    );
    expect(small.locations, hasLength(2));
    expect(() => small.select([0, 1]), rejected);
    expect(
      db.locateHistory(q, HistoryQuery('密约'), scope: historical()).status,
      HistoryStatus.noMatch,
    );
    expect(
      find(scope: historical(kind: HistoryKind.memory)).status,
      HistoryStatus.unavailable,
    );
  });
  test('跨段和代理对保持原始偏移，长章只回读精确片段', () {
    final hit = find().select([0]).read().single;
    expect(hit['chapter'], 2);
    expect(hit['quote'], endsWith('🌊'));
    expect(hit['quote'], contains(testimony));
    final body = '${'潮' * 191}🌊${'风' * 80}证词${'雨' * 400}';
    setBody(sql, 2, body);
    final p = db.locateHistory(
      historyRequest(db),
      HistoryQuery('证词'),
      scope: historical(),
    );
    final q = p.select([0]).read().single;
    expect(q['start'], 191);
    expect(q['quote'], body.substring(191, q['end']));
  });
  test('别名仅来自授权，属性和版本先后排序，同分稳定', () {
    final q = historyRequest(db);
    final alias = HistoryQuery('陈澄', subject: '陈澄');
    expect(
      db.locateHistory(q, alias, scope: historical(aliases: {})).locations,
      hasLength(1),
    );
    expect(
      db
          .locateHistory(q, alias, scope: historical())
          .locations
          .map((e) => e['chapter']),
      [64, 42],
    );
    expect(
      db
          .locateHistory(
            q,
            HistoryQuery('蓝印', version: 'v9'),
            scope: historical(),
          )
          .locations
          .first['chapter'],
      9,
    );
    expect(find().view, find().view);
  });
  test('不可见、未采用、区间外和待复查材料不影响任何可见字段', () {
    final before = find().view;
    setBody(sql, 1, '${'水' * 255}禁字陈默');
    setBody(sql, 12, '陈默');
    setBody(sql, 3, '陈默', old: true);
    setBody(sql, 101, '林舟在渡口等信。陈默');
    expect(find().view, before);
    sql.execute('UPDATE chapters SET review=1 WHERE number=2');
    expect(find().locations.first['chapter'], 3);
  });
  test('回读重验摘要、有效版本、争议和实验开关世代', () async {
    final old = find().select([0]);
    setBody(sql, 2, '篡改' * 3500);
    expect(old.read, rejected);
    final second = find().select([0]);
    sql.execute("UPDATE chapters SET head='v0' WHERE number=3");
    expect(second.read, rejected);
    final third = find().select([0]);
    dispute(sql, 4);
    expect(third.read, rejected);
    final fourth = find().select([0]);
    sql.execute('UPDATE lab SET epoch=epoch+1');
    expect(fourth.read, rejected);
  });
  test('新路径只给选中片段，主创亲读才能引用，登记接受保留选外', () async {
    final page = find(), pick = page.select([0]);
    final hit = pick.read().single;
    final q = historyRequest(db);
    final r = await db.author(q, history: pick);
    expect(calls.first['catalog'], hasLength(1));
    expect(calls.first['history'], isEmpty);
    expect(pick.read, rejected);
    expect(await db.author(q, history: pick), r);
    await expectLater(db.author(q), rejected);
    final draft = goal()['drafts'].single;
    expect(draft['valid'], isTrue);
    expect(draft['cited'].single['digest'], digest(hit['quote']));
    final reg = await register();
    await accept(reg);
    expect((await db.load()).work(book).chapters.last.body, '她在渡口等信。空白');
  });
  for (final stage in ['交稿', '登记', '接受', '撤权']) {
    test('$stage 前依据变化，拒绝沿用旧引用', () async {
      if (stage == '交稿') {
        final read = fixture;
        fixture = (j) async {
          if (j['history'].isNotEmpty) dispute(sql, 2);
          return read(j);
        };
      }
      await run();
      if (stage == '交稿') {
        expect(goal()['drafts'], isEmpty);
      } else if (stage == '登记') {
        dispute(sql, 2);
        await expectLater(register(), rejected);
      } else {
        final reg = await register();
        if (stage == '接受') {
          dispute(sql, 2);
        } else {
          await db.author(control('revoke'));
        }
        await expectLater(accept(reg), rejected);
      }
      expect(db.body(book, 'c101', 'v101'), startsWith('林舟'));
    });
  }
  for (final (share, h5) in [(false, true), (true, false), (true, true)]) {
    test('范围转交 $share 和原授权 $h5 需要同时成立', () async {
      const task = '核对原句';
      fixture = (j) async {
        final List h = j['history'];
        if (j['goal'] == task || h.length > 1) {
          return {'kind': 'answer', 'text': '查证结束', 'refs': []};
        }
        if (h.isEmpty) {
          return {'kind': 'tool', 'name': 'read', 'args': j['catalog'].first};
        }
        return spawn(
          'share',
          question: task,
          refs: [h.first['observation']['matches'].single['ref']],
        );
      };
      final q = historyRequest(
        db,
        rights: ['read', 'delegate', 'edit', if (h5) 'share'],
      );
      await db.author(
        q,
        history: find(
          request: q,
          scope: historical(share: share),
        ).select([0]),
      );
      expect(calls.any((j) => j['goal'] == task), share && h5);
    });
  }
  test('人物只读当时可见的事实，回到在用原文复核，争议后失效', () async {
    await remember(db, noise: true);
    final scope = historical(kind: HistoryKind.memory, share: true);
    final q = historyRequest(db, observer: '林舟');
    final page = find(scope: scope, request: q);
    expect(page.locations, hasLength(1));
    final pick = page.select([0]);
    final fact = pick.read().single;
    expect(fact['source'], 'fact');
    expect(fact['quote'], contains('只听说过名字'));
    expect(fact['quote'], isNot(contains('船夫')));
    expect(
      find(
        scope: scope,
        request: historyRequest(db, observer: '路人'),
      ).locations,
      isEmpty,
    );
    fixture = (j) async {
      final List h = j['history'];
      if (h.isEmpty) {
        return {
          'kind': 'tool',
          'name': 'knowledge',
          'args': {'query': '陈默'},
        };
      }
      return {
        'kind': 'replace',
        'text': '她',
        'refs': [h.first['observation']['matches'].single['ref']],
      };
    };
    await db.author(q, history: pick);
    expect(jsonEncode(calls), isNot(contains('私下密约')));
    expect(goal()['drafts'].single['cited'].single['source'], 'fact');
    dispute(sql, 2);
    await expectLater(register(), rejected);
  });
  test('人物能定位第十六条以外的有效记忆，截止点之前无证据', () async {
    await remember(db);
    final q = historyRequest(db, observer: '小禾');
    HistoryPage at(int n) => db.locateHistory(
      q,
      HistoryQuery('阿澄'),
      scope: historical(kind: HistoryKind.memory, until: n),
    );
    expect(at(41).status, HistoryStatus.unavailable);
    final p = at(100);
    expect(p.locations.single['chapter'], 42);
    expect(p.select([0]).read().single['quote'], contains('约在西桥'));
    expect(at(42).locations, p.locations);
    final old = p.select([0]);
    sql.execute("UPDATE chapters SET head='unused' WHERE number=42");
    expect(old.read, rejected);
    expect(at(100).locations, isEmpty);
  });
  test('补充收紧授权后不自动开放近章和其他材料', () async {
    await remember(db);
    await run();
    fixture = (j) async {
      final List h = j['history'];
      if (h.isEmpty) {
        return {
          'kind': 'tool',
          'name': 'knowledge',
          'args': {'query': '林舟'},
        };
      }
      return {'kind': 'answer', 'text': '证据不足', 'refs': []};
    };
    calls.clear();
    await db.author(
      control('add', {
        'text': '保留原稿',
        'grants': ['memory'],
      }),
    );
    expect(calls.first.containsKey('catalog'), isFalse);
    expect(calls.last['history'].first['observation']['scanned'], isEmpty);
    expect(jsonEncode(calls), isNot(contains(testimony)));
  });
  test('同一授权下改变截止点、扫描量和排序，原始区间可复核', () {
    final q = historyRequest(db);
    final key = HistoryQuery('蓝印', subject: '陈澄');
    HistoryPage scan(bool ranked) =>
        db.locateHistory(q, key, ranked: ranked, scope: historical());
    expect(scan(false).locations.map((e) => e['chapter']), [3, 4, 5, 6, 7]);
    final page = scan(true);
    expect(page.locations.take(2).map((e) => e['chapter']), [64, 42]);
    expect(page.scanned, scan(false).scanned);
    expect(page.select([1]).read().single['quote'], aliasLine);
    final small = db.locateHistory(
      q,
      query,
      scope: historical(),
      scanUnits: 6384,
    );
    expect(small.status, HistoryStatus.budget);
    expect(small.locations.single['chapter'], 2);
    expect(small.more, isTrue);
    expect(
      db.locateHistory(q, key, scope: historical(until: 41)).locations,
      scan(false).locations,
    );
  });
}
