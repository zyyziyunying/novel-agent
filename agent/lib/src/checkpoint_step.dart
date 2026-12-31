part of 'sqlite_library.dart';

/// One explicitly authorized local action. There is no timer, auto-wake,
/// provider transport or recursive child execution in the recovery driver.
extension CheckpointSteps on SqliteLibrary {
  Future<Json> stepCheckpoint(
    CheckpointRef ref, {
    required String token,
    String run = 'lead',
    String? reply,
  }) async {
    if (_stepping.containsKey(ref.session)) throw _busy;
    final b = _branch(ref);
    _stepping[ref.session] = b;
    try {
      _validBranch(b);
      if (token != b.token ||
          b.behind ||
          _owners[ref.session] != b.link['generation'] ||
          b.replay.hold != null) {
        throw _busy;
      }
      final r = b.replay, c = b.context;
      final hidden = _concealed(ref.work, c['basis']['number']);
      if (reply != null) {
        final text = readText(reply);
        final rights = _narrow(c['grants'], {'text': text});
        if (run != 'lead' ||
            r.phase != 'waiting' ||
            text.length > 1024 ||
            _blocked(hidden, text) ||
            digest(rights) != digest(c['grants'])) {
          throw _invalidDraft;
        }
        _recordStep(b, 'reply', run, {'author': text});
      } else {
        if (r.phase != 'ready' ||
            run != 'lead' && r.jobs[run]?['state'] != 'ready') {
          throw _busy;
        }
        await _decideStep(b, run, hidden);
      }
      return _summary(b);
    } finally {
      _stepping.remove(ref.session);
      b.journal.close();
    }
  }

  void _recordStep(_Branch b, String kind, String run, Json data) {
    _validBranch(b);
    b.journal.append(b.replay, _ticks(), kind, run, data, boundary: _boundary);
    _transaction(() {
      _validBranch(b);
      _link(b);
    });
    _boundary?.call(kind);
  }

  // Rehydrate only already authorized references, by exact source digest.
  Json _hydrate(Json entry, List<Passage> grants, String w) {
    final copy = _copyRecord(entry);
    for (final Json m in copy['observation']?['matches'] ?? []) {
      final pin = Map<String, dynamic>.of(m)..remove('ref');
      final g = grants
          .where(
            (g) =>
                g.source.name == pin['source'] &&
                g.pin.entries.every((p) => pin[p.key] == p.value),
          )
          .firstOrNull;
      final quote = g?.load();
      if (g == null ||
          quote == null ||
          g.current?.call() == false ||
          digest(
                _source(w, {...g.pin, 'source': g.source.name, 'quote': quote}),
              ) !=
              digest(pin)) {
        throw _invalidDraft;
      }
      m
        ..remove('id')
        ..remove('digest')
        ..['quote'] = quote;
    }
    return copy;
  }

  Future<void> _decideStep(_Branch b, String run, List<String> hidden) async {
    final r = b.replay, c = b.context, w = b.ref.work;
    final child = run != 'lead';
    final Json? spec = r.jobs[run]?['spec'];
    final fresh = spec?['mode'] == 'fresh';
    final int n = c['basis']['number'], until = spec?['until'] ?? n;
    final List rights = c['grants'];
    final all = _materials(w, c, hidden);
    final grants = child
        ? [
            for (final g in all)
              if (!fresh &&
                  g.transferable &&
                  g.chapter <= until &&
                  (spec!['refs'] as List).any((id) {
                    final pin = r.refs[id]?['pin'];
                    return pin != null &&
                        g.pin.entries.every((e) => pin[e.key] == e.value);
                  }))
                g,
          ]
        : all;
    final room = ReadingRoom(
      w,
      until,
      grants,
      observer: child ? null : c['observer'],
      adopted: grants.map((g) => g.document).whereType<DocumentReference>(),
    );
    final tools = {
      if (child ? grants.isNotEmpty : rights.contains('read')) Tool.read,
      if (child
          ? grants.isNotEmpty
          : rights.contains('read') || rights.contains('reference'))
        Tool.search,
      if (!child && rights.contains('memory')) Tool.knowledge,
    };
    if (child &&
        (r.attempts.where((a) => a['run'] == run).length >= 8 ||
            r.budget['requests'] < 2)) {
      throw const Denied('childLimit');
    }
    final selection = _selection(w, _json(c['selection']));
    final binding = (
      run: run,
      work: w,
      branch: b.ref.session,
      revision: r.scope,
      target: c['target'] as int,
      permission: c['permission'] as int,
      model: OpenAiWriter.sol.id,
      methods: digest([]),
      rule: projectionRule,
      child: child,
    );
    final history = [
      for (final Json e in r.history(run)) _hydrate(e, grants, w),
    ];
    final frame = ContextFrame(
      binding: binding,
      task: {
        'goal': child
            ? (fresh ? '独立阅读选段，报告直观感受。' : spec!['question'])
            : c['instruction'],
        'canEdit': !child && rights.contains('edit'),
        if (!child && rights.contains('delegate'))
          'collaboration': {
            'modes': ['fresh', 'scoped'],
            'operations': ['spawn', 'wait', 'cancel'],
          },
        'target': c['target'],
        'permission': c['permission'],
        'policy': 'h7-offline',
        if (until == n) 'selection': selection.visible,
        'until': until,
        if (!child) 'observer': ?c['observer'],
        'tools': [for (final t in tools) t.description],
        if (tools.contains(Tool.read)) 'catalog': room.catalog,
      },
      events: [
        for (final (i, e) in history.indexed) ContextEvent(binding, i + 1, e),
      ],
      remaining: {
        'tools': r.budget['tools'],
        'decisions': r.budget['requests'],
        'readUnitsPerQuery': room.limit,
        'time': c['checkpoint']['until'] - _ticks(),
      },
      budget: InputBudget(
        single: 16384,
        window: 32768,
        output: 2048,
        margin: 512,
        remaining: r.budget['input'],
        reserved: 0,
        finish: child ? 32000 : 0,
      ),
    );
    late Json projection;
    final window = BoundedContext(
      onMeasure: (row) {
        projection = {
          for (final key in ['ranges', 'cursor', 'rule', 'wireSha256', 'units'])
            key: row[key],
        };
      },
    );
    int? output;
    Json settlement;
    try {
      final decision = await window.decide(
        read: (_) {
          _validBranch(b);
          return frame;
        },
        verify: (id, pin) =>
            r.refs[id]?['run'] == run &&
            digest(r.refs[id]['pin']) ==
                digest({..._source(w, pin), 'ref': id}),
        permits: (value) => !_blocked(hidden, value),
        script: (view) async {
          _boundary?.call('beforeReserve');
          _recordStep(b, 'reserve', run, {
            'action': r.attempts.length + 1,
            'input': digest(view),
            'units': projection['units'],
            'projection': projection,
          });
          _recordStep(b, 'sent', run, {});
          _validBranch(b);
          final response = await _fixture(view);
          final size = jsonEncode(response).length;
          if (size > 2048) throw const Denied('outputLimit');
          output = size;
          return response;
        },
      );
      if (child && r.jobs[run]['state'] == 'cancelled') {
        _recordStep(b, 'late', run, {'output': output});
        return;
      }
      settlement = _settlement(
        b,
        run,
        decision,
        room,
        tools,
        selection,
        hidden,
      );
    } on Object {
      // A thrown transport before a receipt remains unknown. A known but
      // invalid/late response is accounting only, never an action or report.
      if (!_closed && r.hold?['sent'] == true && output != null) {
        try {
          _validBranch(b);
        } on LibraryFailure {
          b.journal.append(r, _ticks(), 'late', run, {'output': output});
          rethrow;
        }
        _recordStep(
          b,
          r.jobs[run]?['state'] == 'cancelled' ? 'late' : 'invalid',
          run,
          {'output': output},
        );
      }
      rethrow;
    }
    _recordStep(b, 'settle', run, {...settlement, 'output': output!});
    if (r.jobs[run]?['state'] == 'reported') {
      _recordStep(b, 'received', run, {});
    }
  }

  Json _settlement(
    _Branch b,
    String run,
    Json d,
    ReadingRoom room,
    Set<Tool> tools,
    Selection selection,
    List<String> hidden,
  ) {
    final r = b.replay, c = b.context;
    final child = run != 'lead';
    final result = <String, dynamic>{'decision': d};
    final List rights = c['grants'];
    if (['tool', 'delegate'].contains(d['kind']) &&
        (r.budget['tools'] <= (child ? 1 : 0) ||
            child && r.history(run).length >= 6)) {
      throw const Denied('toolLimit');
    }
    switch (d['kind']) {
      case 'tool':
        final tool = Tool.values.byName(d['name']);
        if (!tools.contains(tool)) throw const Denied('unauthorizedTool');
        var i = 0;
        final o = room.query(
          tool,
          d['args'],
          () => '$run/e${r.attempts.length + 1}-${++i}',
          (g) {
            if (g.current?.call() == false) throw _invalidDraft;
          },
        );
        if (_blocked(hidden, o)) throw _visibility;
        for (final Json hit in o['matches']) {
          if (!child && !room.canForward(hit, room.until)) {
            result['private'] = true;
          }
        }
        result['observation'] = {
          ...o,
          'matches': [
            for (final hit in o['matches'])
              {..._source(b.ref.work, hit), 'ref': hit['ref']},
          ],
        };
      case 'delegate':
        final Json a = d['args'];
        if (child ||
            !rights.contains('delegate') ||
            r.state['keys'].contains(a['key'])) {
          throw const Denied('delegation');
        }
        if (d['name'] == 'spawn') {
          final fresh = a['mode'] == 'fresh';
          if (r.jobs.length >= 8 ||
              r.jobs.values.where((j) => j['state'] == 'ready').length >= 4 ||
              a['until'] > room.until ||
              a['deliverable'] != 'observation' ||
              !['fresh', 'scoped'].contains(a['mode']) ||
              fresh && (a['refs'].isNotEmpty || a['until'] != room.until) ||
              !fresh && r.state['private'] == true) {
            throw const Denied('privateMaterial');
          }
          for (final id in a['refs']) {
            if (r.refs[id]?['run'] != 'lead' ||
                !room.canForward(r.refs[id]['pin'], a['until'])) {
              throw const Denied('notTransferable');
            }
          }
          result['observation'] = {'run': 'r${r.jobs.length + 1}'};
        } else {
          final job = r.jobs[a['run']];
          if (job == null ||
              !['cancel', 'wait'].contains(d['name']) ||
              ['cancelled', 'consumed'].contains(job['state']) ||
              d['name'] == 'wait' && job['state'] != 'received') {
            throw const Denied('unavailableReport');
          }
          result['observation'] = {
            'run': a['run'],
            if (d['name'] == 'wait') 'report': job['report'],
          };
        }
      case 'report':
        if (!child) throw const Denied('invalidReport');
      case 'replace':
        if (child || !rights.contains('edit')) throw _invalidDraft;
        _checkedBody(selection, d['text'], hidden);
      default:
        if (child) throw const Denied('expectedReport');
    }
    return result;
  }
}
