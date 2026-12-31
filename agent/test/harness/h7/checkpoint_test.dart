import 'dart:async';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';
import '../../../tool/h7_retrieval_fixture.dart';
import '../../support/library_commands.dart';
import '../h4/transactions_test.dart' show seed, w, original;
import '../h2/scenario.dart' show spawn, waitFor;

const ref = CheckpointRef(w, 'g', 'g');
AuthorRequest goal(
  SqliteLibrary db, {
  String op = 'start',
  String id = 'g',
  Json fields = const {},
}) => AuthorRequest.fromJson({
  'id': id,
  'work': w,
  'op': op,
  'revision': db.revision,
  if (op == 'start') ...{
    'chapter': 'c2',
    'version': 'version-5',
    'start': 2,
    'end': 11,
    'text': '核实暗号',
    'grants': ['edit', 'read', 'delegate'],
  } else ...{
    'root': 'g',
    'control': 1,
  },
  ...fields,
});
Json ask() => {'kind': 'ask', 'text': '要留什么？'};
Json replace([List<String> refs = const []]) => {
  'kind': 'replace',
  'text': '她等着。',
  'refs': refs,
};
Json report() => {
  'kind': 'report',
  'text': '我注意到敲门声。',
  'refs': [],
  'counterRefs': [],
  'gaps': [],
};
Future<Json> step(SqliteLibrary db, {String run = 'lead', String? reply}) =>
    db.stepCheckpoint(
      ref,
      token: db.checkpointStatus(ref)['token'],
      run: run,
      reply: reply,
    );
Json restore(SqliteLibrary db, [String request = 'restore']) =>
    db.restoreCheckpoint(
      ref,
      request: request,
      token: db.checkpointStatus(ref)['token'],
    );
Future<Json> register(SqliteLibrary db) => db.author(
  goal(
    db,
    op: 'register',
    id: 'reg',
    fields: {
      'round': 1,
      'draft': db.authorView(w)['goals'].single['drafts'].single['id'],
    },
  ),
);
LibraryCommand accept(int rev, String id) => command(
  'accept',
  rev,
  'acceptProposal',
  {'proposalId': id},
  target: CommandTarget.work(w),
);

void main() {
  late AuthorSite site;
  late SqliteLibrary db;
  late Database sql;
  final calls = <Json>[];
  late FutureOr<Json> Function(Json) script;
  void open() {
    db = site.open(
      onOpen: (d) => sql = d,
      fixture: (j) async {
        calls.add(j);
        return script(j);
      },
    );
  }

  void restart() {
    db.close();
    open();
  }

  Json status() => db.checkpointStatus(ref);
  Json view() => db.authorView(w)['goals'].single;
  void mutate(String statement) {
    final file = RunFile.fromTicket(
      sql.select('SELECT ticket FROM sessions').single['ticket'],
    );
    final other = sqlite3.open(
      '.local/${file.token}/events.sqlite',
      mode: OpenMode.readWrite,
    );
    try {
      other.execute(statement);
    } finally {
      other.dispose();
    }
  }

  setUp(() async {
    site = AuthorSite.create(checkpoints: true);
    calls.clear();
    script = (j) => ask();
    open();
    await seed(db);
    await db.author(goal(db));
  });
  tearDown(() {
    db.close();
  });
  Matcher failure(String code) =>
      throwsA(isA<LibraryFailure>().having((e) => e.code, 'code', code));
  test('新目标不派发，重开、查看、恢复和回答也不派发，显式推进才交稿', () async {
    expect(calls, isEmpty);
    expect((await step(db))['phase'], 'waiting');
    final token = status()['token'];
    restart();
    expect(status()['owner'], false);
    await expectLater(step(db), failure('checkpoint_busy'));
    final receipt = restore(db);
    expect(receipt['phase'], 'waiting');
    expect(
      db.restoreCheckpoint(ref, request: 'restore', token: token),
      receipt,
    );
    expect(() => restore(db), failure('request_conflict'));
    expect(() => restore(db, 'second'), failure('checkpoint_busy'));
    await step(db, reply: '留风声');
    expect(calls, hasLength(1));
    script = (_) => replace();
    expect((await step(db))['phase'], 'done');
    expect(calls.last['history'].last, {'author': '留风声'});
    final reg = await register(db);
    final decision = accept(db.revision, reg['proposal']);
    restart();
    await LibraryService(db).executeChange(decision);
    expect(
      (await db.load()).work(w).chapters[1].body,
      original.replaceRange(2, 11, '她等着。'),
    );
    expect(db.revision, 9);
    expect(calls, hasLength(2));
  });
  test('私有片段仅存定位，恢复后可核原句与引用，不能转授', () async {
    script = (j) => {
      'kind': 'tool',
      'name': 'read',
      'args': j['catalog'].first,
    };
    await step(db);
    expect(status()['private'], true);
    mutate(
      "CREATE TEMP TABLE guard(x INTEGER CHECK(x=0)); INSERT INTO guard SELECT instr(body,'只有哥哥') FROM snapshot;",
    );
    restart();
    restore(db);
    script = (_) => spawn('leak');
    await expectLater(step(db), throwsA(isA<Denied>()));
    expect(
      calls.last['history'].first['observation']['matches'].single['quote'],
      contains('只有哥哥'),
    );
    expect(status()['jobs'], isEmpty);
  });
  test('报告未领取与已领取分别恢复，子级短名、取舍和余额保持', () async {
    script = (_) => spawn('ask', blind: true)..['args']['until'] = 2;
    await step(db);
    script = (_) => report();
    await step(db, run: 'r1');
    final before = status();
    restart();
    restore(db);
    expect(status()['budget'], before['budget']);
    expect(status()['jobs'], {'r1': 'received'});
    script = (_) => waitFor('r1');
    await step(db);
    restart();
    restore(db, 'again');
    expect(status()['consumed'], ['r1']);
    script = (_) => {
      ...replace(),
      'uses': [
        {'run': 'r1', 'adopt': true, 'reason': '保留声音'},
      ],
    };
    await step(db);
    expect(view()['drafts'].single['reports'].single['use']['adopt'], true);
    expect(status()['attempts'], 4);
    expect(calls, hasLength(4));
  });
  test('快照损坏可由完整事件重建', () async {
    await step(db);
    final before = status();
    mutate("UPDATE snapshot SET body='bad'");
    restart();
    expect(status()['rebuild'], true);
    expect(restore(db)['rebuilt'], true);
    expect(status()['rebuild'], false);
    expect(status()['budget'], before['budget']);
    expect(calls, hasLength(1));
  });
  for (final kind in ['篡改', '缺档', '指针超前', '冲突']) {
    test('$kind 时不得相信快照或续跑', () async {
      await step(db);
      switch (kind) {
        case '篡改':
          mutate("UPDATE events SET body='{}' WHERE seq=2");
        case '缺档':
          mutate('DELETE FROM events WHERE seq=2');
        case '指针超前':
          sql.execute('UPDATE checkpoint_links SET cursor=cursor+1');
        default:
          sql.execute("UPDATE checkpoint_links SET hash='x'");
      }
      restart();
      expect(status, failure('checkpoint_conflict'));
      expect(calls, hasLength(1));
    });
  }
  test('恢复令牌不跨重启，原号只回放回执，拒绝同名跨作品和双开', () async {
    expect(() => site.open(), throwsFormatException);
    final token = status()['token'];
    restart();
    final receipt = restore(db);
    restart();
    expect(
      db.restoreCheckpoint(ref, request: 'restore', token: token),
      receipt,
    );
    await expectLater(step(db), failure('checkpoint_busy'));
    expect(
      () => db.restoreCheckpoint(
        const CheckpointRef('other', 'g', 'g'),
        request: 'restore',
        token: token,
      ),
      failure('request_conflict'),
    );
    expect(
      () => db.restoreCheckpoint(ref, request: 'new', token: token),
      failure('checkpoint_busy'),
    );
    expect(calls, isEmpty);
  });
  test('备份隔离只核账，原库可继续，旧格式照常运行', () async {
    await step(db);
    db.close();
    final backup = site.backup();
    final copy = AuthorBackup.fromTicket(backup.ticket).restore().open();
    try {
      expect(copy.checkpointStatus(ref)['blocked'], 'archived');
      expect(() => restore(copy), failure('archived'));
    } finally {
      copy.close();
    }
    open();
    expect(restore(db)['phase'], 'waiting');
    expect(calls, hasLength(1));
    final legacy = AuthorSite.create().open();
    try {
      expect(
        () => legacy.checkpointStatus(ref),
        failure('checkpoint_conflict'),
      );
    } finally {
      legacy.close();
    }
  });
  for (final op in ['correct', 'revoke', 'stop', 'cancel', 'retry']) {
    test('$op 先提交使旧运行失效，迟到只结算', () async {
      final gate = Completer<Json>();
      final started = Completer<void>();
      script = (_) {
        started.complete();
        return gate.future;
      };
      final pending = step(db);
      await started.future;
      await db.author(
        goal(
          db,
          op: op,
          id: 'control',
          fields: {
            if (op == 'correct') 'text': '新目标',
            if (['cancel', 'retry'].contains(op)) 'session': 'g',
          },
        ),
      );
      gate.complete(replace());
      await expectLater(pending, failure('draft_conflict'));
      restart();
      expect(status()['budget']['unknown'], 0);
      expect(() => restore(db), failure('draft_conflict'));
      expect(view()['drafts'], isEmpty);
    });
  }
  test('独立停止调查后，迟到报告只记用量，主创可以继续', () async {
    script = (_) => spawn('reader', blind: true)..['args']['until'] = 2;
    await step(db);
    final gate = Completer<Json>();
    final started = Completer<void>();
    script = (_) {
      started.complete();
      return gate.future;
    };
    final pending = step(db, run: 'r1');
    await started.future;
    await db.author(
      goal(
        db,
        op: 'cancelChild',
        id: 'cancelReader',
        fields: {'session': 'g', 'run': 'r1'},
      ),
    );
    gate.complete(report());
    await pending;
    restart();
    restore(db);
    expect(status()['jobs'], {'r1': 'cancelled'});
    expect(status()['consumed'], isEmpty);
    expect(status()['attempts'], 2);
    script = (_) => replace();
    await step(db);
    expect(view()['drafts'].single['reports'], isEmpty);
  });
  test('作品变化后不能补放旧材料，恢复不能绕开权限检查', () async {
    await step(db);
    await LibraryService(db).executeChange(
      command('edit', db.revision, 'saveChapter', {
        'chapterId': 'c1',
        'body': '没有敲门声。',
      }, target: CommandTarget.work(w)),
    );
    restart();
    expect(() => restore(db), failure('draft_conflict'));
    expect(calls, hasLength(1));
  });
  test('不能通过改版本号让检查点库回退到旧派发路径', () {
    final other = AuthorSite.create(checkpoints: true);
    final downgraded = other.open(
      onOpen: (d) => d.execute('PRAGMA user_version=6'),
    );
    downgraded.close();
    expect(() => other.open().close(), throwsFormatException);
    expect(calls, isEmpty);
  });
  test('同名章节的两部作品不能交换账本或恢复令牌', () async {
    final service = LibraryService(db);
    await service.executeChange(createWork(db.revision, 'second'));
    for (final n in [1, 2]) {
      for (final op in ['createChapter', 'saveChapter']) {
        await service.executeChange(
          command('other-$op-$n', db.revision, op, {
            'chapterId': 'c$n',
            if (op == 'createChapter') 'title': '夜色' else 'body': original,
          }, target: CommandTarget.work('second')),
        );
      }
    }
    final v = sql
        .select("SELECT head FROM chapters WHERE work='second' AND id='c2'")
        .single['head'];
    await db.author(
      goal(db, id: 'other', fields: {'work': 'second', 'version': v}),
    );
    const second = CheckpointRef('second', 'other', 'other');
    final token = status()['token'];
    restart();
    expect(
      () => db.restoreCheckpoint(second, request: 'wrong', token: token),
      failure('checkpoint_busy'),
    );
    sql.execute(
      "UPDATE sessions SET ticket=(SELECT ticket FROM sessions WHERE id='g') WHERE id='other'",
    );
    expect(() => db.checkpointStatus(second), failure('checkpoint_conflict'));
    expect(restore(db)['phase'], 'ready');
    expect(calls, isEmpty);
  });
  test('在途时拒绝第二个执行者，关闭后迟到结果不能改新执行权', () async {
    final gate = Completer<Json>();
    final started = Completer<void>();
    script = (_) {
      started.complete();
      return gate.future;
    };
    final active = step(db);
    await started.future;
    await expectLater(step(db), failure('checkpoint_busy'));
    restart();
    final before = status();
    expect(before['blocked'], 'unknown');
    expect(() => restore(db), failure('unknown'));
    gate.complete(replace());
    await expectLater(active, failure('checkpoint_busy'));
    expect(status(), before);
    expect(view()['drafts'], isEmpty);
    expect(calls, hasLength(1));
  });
  test('原始截止时间跨重启不重置', () async {
    await step(db);
    db.close();
    await Future<void>.delayed(const Duration(milliseconds: 10100));
    open();
    expect(status()['blocked'], 'expired');
    expect(() => restore(db), failure('expired'));
    expect(calls, hasLength(1));
  });
  test('恢复压缩后的原始证据与引用表，限制重放和旧执行者', () async {
    final bookSite = AuthorSite.create(checkpoints: true);
    final cp = const CheckpointRef(book, 'g', 'g');
    var count = 0;
    Future<Json> read(Json j) async {
      count++;
      if (count <= 6) {
        return {'kind': 'tool', 'name': 'read', 'args': j['catalog'].first};
      }
      final ref = j['history'].last['observation']['matches'].single['ref'];
      return replace([ref]);
    }

    var store = bookSite.open(onOpen: (d) => buildFerry(d), fixture: read);
    await store.author(historyRequest(store));
    Json state() => store.checkpointStatus(cp);
    Future<Json> next() => store.stepCheckpoint(cp, token: state()['token']);
    for (var i = 0; i < 6; i++) {
      await next();
    }
    final before = state();
    expect(before['ranges'], isNotEmpty);
    store.close();
    store = bookSite.open(fixture: read);
    try {
      store.restoreCheckpoint(cp, request: 'same', token: before['token']);
      expect(state()['refs'], before['refs']);
      expect(state()['ranges'], before['ranges']);
      await expectLater(
        store.stepCheckpoint(cp, token: before['token']),
        failure('checkpoint_busy'),
      );
      await next();
      expect(count, 7);
      expect(
        store.authorView(book)['goals'].single['drafts'].single['valid'],
        true,
      );
    } finally {
      store.close();
    }
  });
  test('H7.3 远章在恢复前变为争议材料时拒绝加载', () async {
    final site = AuthorSite.create(checkpoints: true);
    const cp = CheckpointRef(book, 'g', 'g');
    var store = site.open(
      onOpen: (d) => buildFerry(d),
      fixture: (j) async => {
        'kind': 'tool',
        'name': 'read',
        'args': j['catalog'].first,
      },
    );
    final q = historyRequest(store);
    final pick = store
        .locateHistory(q, HistoryQuery('陈默'), scope: historical())
        .select([0]);
    await store.author(q, history: pick);
    final state = await store.stepCheckpoint(
      cp,
      token: store.checkpointStatus(cp)['token'],
    );
    store.close();
    store = site.open(onOpen: (d) => dispute(d, 2));
    try {
      expect(
        () => store.restoreCheckpoint(
          cp,
          request: 'stale',
          token: state['token'],
        ),
        failure('draft_conflict'),
      );
    } finally {
      store.close();
    }
  });
}
