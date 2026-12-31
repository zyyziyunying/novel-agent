part of 'evidence_cases.dart';

// Keep the SQLite grant alive across the fold. It is never sent to the actor.
final class FerryPageSource {
  FerryPageSource(SqliteLibrary db, Json plan) {
    final request = AuthorRequest.fromJson({
      ...ferry
          .historyRequest(db, target: 100, rights: ['read'], text: plan['goal'])
          .data,
      'end': 8,
    });
    final clock = Stopwatch()..start();
    final page = db.locateHistory(
      request,
      HistoryQuery('陈默'),
      scope: ferry.historical(last: 99, until: 99, aliases: {}),
    );
    final locateUs = clock.elapsedMicroseconds;
    clock.reset();
    selection = page.select([0]);
    original = selection.read().single;
    probe = (
      query: '陈默',
      hit: original,
      scan: page.scanned,
      locateUs: locateUs,
      readUs: clock.elapsedMicroseconds,
    );
    check(
      original['version'] == 'v2' && original['quote'].contains(plan['first']),
      'unverified witness',
    );
  }
  late final HistorySelection selection;
  late final Json original;
  late final base.Probe probe;
}

Future<Session> _fold(
  base.Trail trail,
  RereadLimit limit, {
  bool Function()? live,
}) async {
  final s = Session(trail.task, quota: limit, live: live);
  for (final turn in trail.turns.take(20)) {
    final hit = turn.event['observation']['matches'].single;
    s.append(
      turn.event,
      reopen: () => Map<String, dynamic>.of(hit)..remove('ref'),
    );
  }
  await s.step();
  check(s.window.hidden(2), 'expected folded source');
  return s;
}

Future<Json> _changedVersion(Json plan, String guide) async {
  late Database sql;
  final db = AuthorSite.create().open(onOpen: (d) => sql = d);
  try {
    base.prepare(sql, plan, 100, 'distinct');
    final probes = base.collect(db, plan, 100, 'distinct', count: 20);
    final source = FerryPageSource(db, plan);
    final trail = base.Trail(
      plan,
      100,
      [probes[1], source.probe, ...probes.skip(2)],
      split: false,
      policy: guide,
    );
    final s = Session(trail.task);
    for (final (i, t) in trail.turns.indexed) {
      s.append(
        t.event,
        reopen: i == 1 ? () => source.selection.read().single : null,
      );
    }
    await s.step();
    check(s.window.hidden(2), 'source was not folded');
    await LibraryService(db).executeChange(
      command('edit', db.revision, 'saveChapter', {
        'chapterId': 'c2',
        'body': '船夫没有开口。',
      }, target: CommandTarget.work(ferry.book)),
    );
    final code = await denied(
      'draft_conflict',
      () => s.window.recheck(s.scope, 2),
    );
    final stale = await denied('staleProjection', () => s.step());
    return {'reason': code, 'next': stale, 'reread': s.cost};
  } finally {
    db.close();
  }
}

Future<Json> _rights(base.Trail direct, Json plan) async {
  var allowed = true;
  final revoked = await _fold(direct, RereadLimit.twenty, live: () => allowed);
  allowed = false;
  final no = await denied(
    'staleProjection',
    () => revoked.window.recheck(revoked.scope, 2),
  );
  var observer = '全知';
  final narrowed = await _fold(
    direct,
    RereadLimit.twenty,
    live: () => observer == '全知',
  );
  observer = '林舟';
  final scope = await denied(
    'staleProjection',
    () => narrowed.window.recheck(narrowed.scope, 2),
  );
  late Database sql;
  final db = AuthorSite.create().open(onOpen: (d) => sql = d);
  try {
    ferry.buildFerry(sql, noise: true);
    await ferry.remember(db, noise: true);
    final request = ferry.historyRequest(
      db,
      observer: '小禾',
      rights: ['memory'],
    );
    final grant = ferry.historical(kind: HistoryKind.memory, aliases: {});
    final s = Session({
      ...direct.task,
      'observer': '小禾',
      'tools': [Tool.knowledge.description],
      'selection': {
        'chapter': 'c101',
        'version': 'v101',
        'start': 0,
        'end': 2,
        'text': '林舟',
      },
      'goal': request.data['text'],
      'until': 100,
      'scope': {'kind': 'memory', 'first': 1, 'last': 100, 'until': 100},
    });
    final terms = ['渡口第70日', '阿澄', for (var i = 71; i <= 86; i++) '渡口第$i日'];
    for (final (i, term) in terms.indexed) {
      final page = db.locateHistory(request, HistoryQuery(term), scope: grant);
      final selection = page.select([0]);
      final hit = selection.read().single;
      check(
        hit['source'] == 'fact' && !hit['quote'].contains('私下密约'),
        'private observation',
      );
      final room = ReadingRoom(ferry.book, 100, [
        Passage(
          work: ferry.book,
          chapter: hit['chapter'],
          version: hit['version'],
          start: hit['start'],
          end: hit['end'],
          load: () => hit['quote'],
          source: Source.fact,
          observer: '小禾',
        ),
      ], observer: '小禾');
      final args = <String, dynamic>{'query': term};
      s.append({
        'decision': {'kind': 'tool', 'name': 'knowledge', 'args': args},
        'observation': room.query(Tool.knowledge, args, () => 'm$i', (_) {}),
      }, reopen: () => {...selection.read().single, 'observer': '小禾'});
    }
    await s.step(cap: 8192);
    check(
      s.window.hidden(2) && !jsonEncode(s.view).contains('约在西桥'),
      'memory was visible',
    );
    ferry.dispute(sql, 42);
    final fact = await denied(
      'draft_conflict',
      () => s.window.recheck(s.scope, 2),
    );
    return {
      'revoked': no,
      'narrowed': scope,
      'disputedFact': fact,
      'costs': [revoked.cost, narrowed.cost, s.cost],
    };
  } finally {
    db.close();
  }
}
