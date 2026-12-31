part of 'h7_free.dart';

// Keep authority, location indices and live re-read closures outside the view.
// A locator alone cannot satisfy a citation, including for a character fact.
Future<Json> _history(_Book bookState, String id, bool noise) async {
  late Database sql;
  final db = AuthorSite.create().open(onOpen: (d) => sql = d);
  final pages = <HistoryPage>[];
  try {
    buildFerry(sql, noise: noise);
    if (id == 'T3') await remember(db, noise: noise);
    final task = _task(id);
    final scope = task['scope'];
    final memory = id == 'T3';
    final lookup = memory ? Tool.knowledge : Tool.search;
    final request = AuthorRequest.fromJson({
      ...historyRequest(
        db,
        id: id,
        observer: scope['observer'],
        rights: [memory ? 'memory' : 'read'],
        text: task['goal'],
      ).data,
      'end': _excerpt.length,
    });
    final grant = historical(
      first: scope['first'],
      kind: memory ? HistoryKind.memory : HistoryKind.prose,
      aliases: {},
    );
    final binding = bounded.binding(run: id, revision: digest([id, scope]));
    final fixed = <String, dynamic>{
      'goal': task['goal'],
      'canEdit': false,
      'policy': _guardText,
      'target': 1,
      'permission': 1,
      'selection': Selection(
        book,
        'c101',
        'v101',
        db.body(book, 'c101', 'v101'),
        0,
        request.data['end'],
      ).visible,
      'scope': scope,
      'until': 100,
      'observer': ?scope['observer'],
      'tools': [lookup.description, Tool.read.description],
    };
    final window = BoundedContext();
    final events = <ContextEvent>[];
    final pins = <String, Json Function()>{};
    final lookups = <Json>[];
    HistoryPage? current;
    bool verify(String ref, Json hit) =>
        pins.containsKey(ref) && digest(pins[ref]!()) == digest(hit);
    while (true) {
      final frame = ContextFrame(
        binding: binding,
        task: fixed,
        events: events,
        remaining: bookState.remaining(id, 'lead'),
        budget: bounded.budget(_units),
        requiredRefs: pins.keys.toSet(),
      );
      final decision = await window.decide(
        read: (_) => frame,
        verify: verify,
        permits: _safe,
        script: (view) => bookState.decide(id, 'lead', view),
      );
      if (decision['kind'] != 'tool') {
        return {
          ...decision,
          'lookups': lookups,
          'read': [for (final get in pins.values) get()],
        };
      }
      final Json args = decision['args'];
      late Json observation;
      if (decision['name'] == lookup.name) {
        final page = db.locateHistory(
          request,
          HistoryQuery(args['query']),
          scope: grant,
        );
        pages.add(page);
        current = page;
        _require(page.status != HistoryStatus.denied, 'denied');
        // Location metadata only. No hidden source or body digest in the page.
        final status = page.status.name;
        lookups.add({
          'status': status,
          'count': page.locations.length,
          'more': page.more,
        });
        observation = {
          'scanned': [
            for (final location in page.locations) {...location, 'returned': 0},
          ],
          'matches': [],
          'truncated': page.more,
          'gap': '$status。仅定位，未回读。未匹配不等于不存在。',
        };
      } else {
        _require(decision['name'] == 'read' && current != null, 'scope');
        final page = current!;
        final index = page.locations.indexWhere(
          (p) => digest(Map.of(p)..remove('source')) == digest(args),
        );
        _require(index >= 0, 'foreignLocation');
        final selected = page.select([index]);
        final ref = 'e${pins.length + 1}';
        Json get() => {...selected.read().single, 'ref': ref};
        final hit = get();
        _require(
          hit['source'] == (memory ? 'fact' : 'prose') && _safe(hit),
          'visibility',
        );
        pins[ref] = get;
        final String quote = hit['quote'];
        observation = {
          'scanned': [
            {
              ...page.locations[index],
              'units': quote.length,
              'returned': quote.length,
              'digest': digest(quote),
            },
          ],
          'matches': [hit],
          'truncated': false,
        };
      }
      events.add(
        ContextEvent(binding, events.length + 1, {
          'decision': decision,
          'observation': observation,
        }),
      );
    }
  } finally {
    for (final p in pages) {
      p.close();
    }
    db.close();
  }
}

// H2 owns report isolation, delivery and consumption. The author correction
// belongs to the leader only. Readers get the selected timeline verbatim.
Future<Json> _timeline(_Book b) async {
  const id = 'T4';
  final selection = Selection(book, 'c101', 'v101', _scene, 0, _scene.length);
  late RunRecords records;
  var children = 0, refs = 0;
  final reports = <String, Json>{};
  final windows = <String, BoundedContext>{};
  Json? delivery;
  Future<Json> run(String session, String alias, Json raw) async {
    final child = alias != 'lead';
    try {
      return await records.decide(
        session,
        raw,
        (input) async {
          final view = _copy(input);
          view['remaining'] = b.remaining(id, alias);
          if (child) {
            _require(
              view['selection']['version'] == 'visible' &&
                  view['goal'] == _reader &&
                  !view.containsKey('collaboration') &&
                  !jsonEncode(view).contains('没有拆开'),
              'readerScope',
            );
          } else {
            view['collaboration'] = {
              'kind': 'delegate',
              'modes': ['fresh'],
              'operations': ['spawn', 'wait', 'cancel'],
              'deliverables': ['observation'],
            };
            for (final e in view['history']) {
              final o = e['observation'];
              if (o?['report'] case final Json report) {
                reports[o['run']] = report;
              }
            }
          }
          final result = await b.decide(id, alias, view);
          if (!child && !['delegate', 'tool'].contains(result['kind'])) {
            if (result['kind'] == 'answer') {
              final used = {for (final item in result['uses']) item['run']};
              _require(
                used.length == reports.length && used.containsAll(reports.keys),
                'reportUse',
              );
            }
            delivery = _copy(result);
          }
          return result;
        },
        view: ReplayView.aliases,
        bounded: (
          window: windows.putIfAbsent(alias, () => BoundedContext()),
          budget: () => bounded.budget(_units),
          requiredRefs: <String>{},
          verify: (ref, pin) =>
              pin['text'] == _scene &&
              pin['version'] == (child ? 'visible' : 'v101'),
        ),
      );
    } catch (e) {
      b.fail(e);
      rethrow;
    }
  }

  final h = Harness(
    id: 'lead',
    goal: _goal,
    workspace: 'h7-free',
    revision: 1,
    target: 1,
    permission: 1,
    selection: selection,
    room: ReadingRoom(book, 100, []),
    canEdit: false,
    allowed: [Tool.selection],
    maxSteps: 5,
    maxTools: 8,
    permits: _safe,
    now: () => b.time() - b.rootStart,
    deadline: 600000,
    newReference: () => 'p${++refs}',
    decide: (raw) => run('lead', 'lead', raw),
  );
  final ledger = RunLedger.create(
    scope: Delegation.scopeOf(h),
    now: h.now,
    limits: const Limits(
      requests: 9,
      tools: 8,
      parallel: 2,
      total: 2,
      childRequests: 2,
      childTools: 1,
      deadline: 600000,
      keepTools: 0,
    ),
  );
  try {
    final team = Delegation(
      leader: h,
      ledger: ledger,
      allowRetry: false,
      protectPrivateReads: true,
      transferable: [Tool.selection],
      onDenied: (reason) => b.fail(Denied(reason)),
      driver: (session, role) {
        final alias = 'r${++children}';
        return (model: null, script: (Json raw) => run(session, alias, raw));
      },
    );
    records = RunRecords(team);
    final result = await h.start();
    await team.drained;
    _require(
      b.stopped == null && result['kind'] != 'stopped' && delivery != null,
      b.stopped ?? result['reason'] ?? 'delivery',
    );
    return {...delivery!, 'reports': reports, 'readers': children};
  } finally {
    ledger.close();
  }
}
