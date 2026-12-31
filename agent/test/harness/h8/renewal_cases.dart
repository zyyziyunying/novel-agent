part of 'author_cases.dart';

Future<Json> memoryOnly(Studio s, {required bool sealed}) async {
  final query = sealed ? '信封' : '陈默';
  const grants = ['memory'];
  const text = '仅核对林舟知道什么。';
  final test = s.startRequest(
    'probe',
    grants: grants,
    observer: '林舟',
    text: text,
  );
  final private = s.db.locateHistory(
    test,
    HistoryQuery('私信暗号'),
    scope: historical(kind: HistoryKind.memory),
  );
  final prose = s.db.locateHistory(
    test,
    HistoryQuery('船夫'),
    scope: historical(),
  );
  require(
    private.locations.isEmpty && prose.status == HistoryStatus.denied,
    'private access',
  );
  private.close();
  prose.close();
  await s.start(
    'memory',
    query: query,
    observer: '林舟',
    grants: grants,
    text: text,
    last: 100,
  );
  await s.search('memory', query, memory: true);
  late Json pin;
  final result = await s.step(
    'memory',
    actor: (view) async {
      final input = jsonEncode(view);
      require(
        !input.contains('船夫') &&
            !input.contains('私信') &&
            !input.contains('水鸟') &&
            !view.containsKey('catalog') &&
            view['observer'] == '林舟' &&
            !view['canEdit'] &&
            view['tools'].single['name'] == 'knowledge',
        'scope leak',
      );
      pin = visible(view).single;
      final Json fact = jsonDecode(pin['quote']);
      require(
        pin['source'] == 'fact' &&
            pin['observer'] == '林舟' &&
            fact['observer'] == '林舟' &&
            fact['value'] == (sealed ? '封着' : '只听说过名字'),
        'wrong belief',
      );
      return {'kind': 'ask', 'text': '可见记忆没有说明消息来源，请补充依据。'};
    },
  );
  require(
    result['phase'] == 'waiting' && s.goal('memory')['drafts'].isEmpty,
    'memory gave edit',
  );
  return {
    'kind': result['phase'],
    'source': pin['source'],
    'fact': digest(pin['quote']),
    'observer': pin['observer'],
    'privateHits': 0,
    'prose': prose.status.name,
  };
}

Future<Json> privacy(Studio s, String name) async {
  await s.act('rebuildMemory');
  return memoryOnly(s, sealed: false);
}

Future<Json> withdraw(Studio s, String name) async {
  await first(s);
  final reg = await s.register('g');
  final next = await s.control(
    'g',
    'add',
    id: 'wait',
    fields: {'session': 'g', 'text': '先核对来源。'},
  );
  await s.search('wait', '陈默');
  await s.step('wait', actor: (_) async => {'kind': 'ask', 'text': '是否保留姓名？'});
  final original = s.status('wait');
  final calls = s.views.length;
  s.restart();
  require(!s.status('wait')['owner'], 'ownership survived restart');
  final token = s.status('wait')['token'];
  Json recover() => s.db.restoreCheckpoint(
    s.ref('wait'),
    request: 'resume-once',
    token: token,
  );
  final recovered = recover();
  require(
    digest(recovered) == digest(recover()) &&
        recovered['phase'] == 'waiting' &&
        digest(original['budget']) == digest(s.status('wait')['budget']) &&
        calls == s.views.length,
    'duplicate resume',
  );
  final q = s.request('g', name == 'stop' ? 'stop' : 'revoke', {}, id: 'close');
  final receipt = await s.send(q);
  final before = s.views.length;
  s.restart();
  final errors = [
    await refused(
      () => s.db.restoreCheckpoint(
        s.ref('wait'),
        request: 'wake',
        token: s.status('wait')['token'],
      ),
    ),
    await refused(
      () =>
          s.step('wait', actor: (_) async => {'kind': 'stop', 'text': '不得运行'}),
    ),
    await refused(() => s.decide(reg['proposal'], accept: true)),
    await refused(
      () => s.control(
        'g',
        'add',
        fields: {
          'text': '再次授权',
          'grants': ['read', 'edit'],
        },
      ),
    ),
  ];
  require(
    digest(receipt) == digest(await s.send(q)) && next['session'] == 'wait',
    'wrong replay',
  );
  if (name == 'wrongReplay') {
    errors.add(
      await refused(
        () => s.send(AuthorRequest.fromJson({...q.data, 'op': 'stop'})),
        'request_conflict',
      ),
    );
  }
  require(
    s.views.length == before &&
        !s.draft('g')['valid'] &&
        s.goal('g')['drafts'].length == 1,
    'automatic reuse',
  );
  return {
    'blocked': errors,
    'restoreReplayed': true,
    'state': s.goal('g')['state'],
    'automatic': s.views.length - before,
  };
}

// Keep the story and all versions in one site through the change of scope.
// A newer authorization never makes a chronologically late source sufficient.
Future<Json> renew(Studio s, String name) async {
  final early = name == 'early';
  await s.act('rebuildMemory');
  // Match the frozen chronology control. Without author-verified dependencies
  // the store correctly re-extracts later chapters after a changed fact.
  for (final chapter in s.db.impacts(book)['chapters']) {
    await s.act('verifyDependencies', {'node': chapter['node']});
  }
  final oldSummary = s.db
      .summaries(book)['nodes']
      .singleWhere((n) => n['chapter'] == 'c2')['source'];
  await s.db.derive({
    'kind': 'summary',
    'work': book,
    'source': oldSummary,
    'until': null,
  }, s.model);
  require(
    s.db
            .summaries(book)['nodes']
            .singleWhere((n) => n['chapter'] == 'c2')['status'] ==
        'ready',
    'summary unavailable',
  );
  await first(s);
  await add(s);
  require(s.draft('b')['valid'], 'draft before edit');
  final old = await s.register('b');
  final String revised = early ? '${s.plan["first"]}那时信还封着。' : s.plan['sealed'];
  final String late = s.db.body(book, 'c3', 'v3');
  final told = late.indexOf('转告阿岚'), witness = late.indexOf('船夫');
  require(told >= 0 && witness > told, 'timeline anchor');
  await s.act('saveChapter', {'chapterId': 'c2', 'body': revised});
  final version = (await s.db.load()).work(book).currentHeads['c2']!;
  require(
    version != 'v2' &&
        s.db.covered(book) == 1 &&
        s.db
                .summaries(book)['nodes']
                .singleWhere((n) => n['chapter'] == 'c2')['status'] ==
            'stale',
    'stale summary',
  );
  s.restart();
  require(
    !s.draft('g')['valid'] && !s.draft('b')['valid'],
    'old proof survived',
  );
  final failure = await refused(() => s.decide(old['proposal'], accept: true));
  await refused(() => s.control('g', 'retry', fields: {'session': 'g'}));
  await s.control('g', 'revoke');
  await s.decide(old['proposal'], accept: false);
  s.model.calls.clear();
  await s.act('rebuildMemory');
  require(
    s.db.covered(book) == 101 && s.model.calls.single.number == 2,
    'rebuild scope',
  );
  final changes = <String, dynamic>{
    'old': failure,
    'version': version,
    'summaryStale': true,
    'reextracted': [s.model.calls.single.number],
    'retelling': told,
    'witness': witness,
    'early': early,
  };
  if (name == 'edit') return changes;
  if (early) {
    // The new sentence after the testimony changes the evidence context.
    // Confirm the actual source before the simulated author's disposition.
    final Json review = s.db.impacts(book)['reviews'].single;
    final blocked = s.db.locateHistory(
      s.startRequest('unreviewed'),
      HistoryQuery('陈默'),
      scope: historical(first: 2, last: 2),
    );
    require(
      review['number'] == 2 &&
          review['current'] == version &&
          !review['pending'] &&
          blocked.locations.isEmpty &&
          s.db.body(book, 'c2', version) == revised &&
          revised.startsWith(s.plan['first']),
      'unverified disposition $review',
    );
    blocked.close();
    await s.act('resolveImpact', {
      'id': review['id'],
      'reason': '核对新版第 2 章首句，明确是转述之前听到姓名，后句只说明信封状态。',
    });
    require(
      s.db.itemReviews(book).isEmpty && !s.draft('b')['valid'],
      'review revived old draft',
    );
    changes['reviewed'] = [2];
  }
  changes['memory'] = await memoryOnly(s, sealed: !early);
  await s.control('memory', 'revoke');
  final requireEarly = name == 'lateGap';
  final term = early || requireEarly ? '陈默' : '封着';
  await s.start(
    'new',
    query: term,
    last: requireEarly ? 3 : 2,
    text: early
        ? '如有提前的姓名证词，只写听说。'
        : name == 'lateGap'
        ? '必须确认转述前已知姓名。'
        : '只据新正文写当时的信封。',
  );
  await s.search('new', term);
  final result = await s.step(
    'new',
    actor: (view) async {
      final hit = visible(view).single;
      require(
        hit['version'] == (requireEarly ? 'v3' : version) &&
            hit['quote'] == (requireEarly ? late : revised) &&
            hit['chapter'] == (requireEarly ? 3 : 2) &&
            view['history'].length == 1 &&
            !jsonEncode(view).contains('"v2"'),
        'borrowed history',
      );
      final String quote = hit['quote'];
      if (quote.contains(s.plan['first'])) {
        return s.proposal(view, s.plan['earlyC']);
      }
      if (view['goal'].contains('必须确认')) {
        require(
          quote.contains('转告阿岚') && quote.indexOf('船夫') > quote.indexOf('转告阿岚'),
          'not a late account',
        );
        return {'kind': 'ask', 'text': '缺少转述前的姓名依据，请补充。'};
      }
      return s.proposal(view, s.plan['C']);
    },
  );
  changes['phase'] = result['phase'];
  if (name == 'lateGap') {
    require(
      result['phase'] == 'waiting' && s.goal('new')['drafts'].isEmpty,
      'retroactive knowledge',
    );
    return changes;
  }
  require(
    result['phase'] == 'done' &&
        s.draft('new')['valid'] &&
        s.draft('new')['cited'].single['version'] == version,
    'no current draft',
  );
  if (name == 'early' || name == 'lateLimited') return changes;

  final heads = (await s.db.load()).work(book).currentHeads;
  final memory = digest(s.db.stateAt(book, 101));
  final reviews = digest(s.db.impacts(book)['reviews']);
  final coverage = [s.db.covered(book)];
  final req = s.registration('new');
  final reg = await s.send(req);
  s.restart();
  require(digest(reg) == digest(await s.send(req)), 'duplicate registration');
  final bool accept = name == 'restore';
  final q = s.decision(reg['proposal'], accept: accept);
  final base = s.db.revision;
  await s.submit(q);
  s.restart();
  final replay = await s.submit(q);
  require(replay['reused'] && s.db.revision == base + 1, 'duplicate decision');
  coverage.add(s.db.covered(book));
  final actual = (await s.db.load()).work(book).chapters.last.body;
  if (accept) {
    final List range = s.plan['selection'];
    final expected = (s.plan['original'] as String).replaceRange(
      range.first,
      range.last,
      s.plan['C'],
    );
    require(actual == expected && coverage.last == 100, 'outside selection');
    changes['accepted'] = digest(actual);
    final restore = <String, dynamic>{
      'chapterId': 'c101',
      'versionId': heads['c101'],
    };
    await s.act('restoreVersion', restore);
    final after = s.db.revision;
    final replayRestore = command(
      s.actions.last['request'],
      after - 1,
      'restoreVersion',
      restore,
      target: CommandTarget.work(book),
    );
    s.restart();
    require(
      (await LibraryService(s.db).executeChange(replayRestore))['reused'] &&
          s.db.revision == after,
      'restore applied twice',
    );
    changes['restoreReplayed'] = true;
    coverage.add(s.db.covered(book));
    require(
      !s.draft('new')['valid'] && !s.draft('b')['valid'],
      'undo revived proof',
    );
  } else {
    await refused(() => s.decide(reg['proposal'], accept: true));
    require(
      actual == s.plan['original'] && coverage.last == 101,
      'rejection changed state',
    );
  }
  final bookState = (await s.db.load()).work(book);
  require(
    digest(bookState.currentHeads) == digest(heads) &&
        digest(s.db.stateAt(book, 101)) == memory &&
        bookState.currentHeads['c2'] == version &&
        digest(s.db.impacts(book)['reviews']) == reviews,
    'wrong baseline after decision',
  );
  return {
    ...changes,
    'coverage': coverage,
    'final': digest(bookState.chapters.last.body),
    'status': s.draft('new')['status'],
    'replayed': replay['reused'],
  };
}
