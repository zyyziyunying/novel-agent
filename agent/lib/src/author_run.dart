part of 'sqlite_library.dart';

extension AuthorRuns on SqliteLibrary {
  Json authorView(String w, {String? request}) {
    _labOnly();
    _requireWork(w);
    final lab = _lab;
    return {
      'enabled': lab['enabled'] == 1,
      'epoch': lab['epoch'],
      'work': w,
      if (request != null) 'receipt': authorResult(w, request),
      'goals': [
        for (final g in _db.select(
          'SELECT * FROM goals WHERE work=? ORDER BY rowid DESC',
          [w],
        ))
          {
            ...g,
            'selection': _json(g['selection']),
            'sessions': [
              for (final a in _db.select(
                'SELECT id,state,log FROM sessions WHERE work=? AND goal=? ORDER BY rowid DESC',
                [w, g['id']],
              ))
                {
                  'id': a['id'],
                  'state': a['state'],
                  'log': a['log'] == null ? null : _json(a['log']),
                },
            ],
            'drafts': [
              for (final d in _db.select(
                '''SELECT m.*,r.id proposal,r.round,p.status FROM manuscripts m LEFT JOIN registration r ON m.work=r.work AND m.id=r.draft LEFT JOIN proposals p ON p.work=r.work AND p.id=r.id WHERE m.work=? AND m.goal=? ORDER BY m.rowid''',
                [w, g['id']],
              ))
                _showDraft({...d}),
            ],
          },
      ],
    };
  }

  Json? authorResult(String w, String id) {
    final row = _db.select(
      'SELECT data FROM author_results WHERE request=? UNION ALL SELECT data FROM control_results WHERE request=?',
      [id, id],
    ).firstOrNull;
    if (row == null) return null;
    final result = _json(row['data']);
    return result['work'] == w ? result : null;
  }

  Json _showDraft(Json row) {
    final data = <String, dynamic>{
      for (final k in ['id', 'session', 'status', 'proposal', 'round'])
        k: row[k],
    };
    try {
      final proof = _json(_get(row['proof'], '工作稿'));
      for (final k in [
        'fragment',
        'sources',
        'target',
        'permission',
        'attempt',
        'origin',
        'revision',
      ]) {
        data[k] = proof[k];
      }
      _validateDraft(row['work'], row['goal'], row['id']);
      data['valid'] =
          row['round'] == null ||
          row['round'] == _goal(row['work'], row['goal'])['round'];
    } on Object {
      data['valid'] = false;
    }
    return data;
  }

  Future<Json> author(
    AuthorRequest q, {
    void Function(String)? checkpoint,
  }) async {
    _labOnly();
    final j = q.data, w = q.work, id = q.id, op = q.op;
    final root = op == 'start' ? id : j['root'] as String?;
    RunFile? run;
    Json? context;
    final response = _transaction(() {
      _requireWork(w);
      final old = _db.select('SELECT * FROM control_results WHERE request=?', [
        id,
      ]).firstOrNull;
      if (old != null) {
        if (old['fp'] != q.fingerprint) throw _requestConflict;
        return _json(old['data']);
      }
      if (op == 'register') {
        final result = _register(q);
        checkpoint?.call('registering');
        return result;
      }
      if (receipt(id) != null ||
          _db.select('SELECT 1 FROM memory_runs WHERE request=?', [
            id,
          ]).isNotEmpty) {
        throw _requestConflict;
      }
      final lab = _lab;
      final result = <String, dynamic>{
        'work': w,
        'request': id,
        'root': root,
        'op': op,
      };
      if (root == null) {
        if (j['epoch'] != lab['epoch']) throw _invalidDraft;
        _db.execute('UPDATE lab SET enabled=?,epoch=epoch+1', [
          op == 'enable' ? 1 : 0,
        ]);
        if (op == 'disable') {
          _db.execute(
            "UPDATE sessions SET state='cancelled' WHERE state='running'",
          );
        }
      } else {
        if (op == 'start') {
          _expected(j['revision']);
          final s = Selection(
            w,
            j['chapter'],
            j['version'],
            body(w, j['chapter'], j['version']),
            j['start'],
            j['end'],
          );
          if (s.end - s.start > 4096) throw const FormatException('请缩小选段');
          _selection(w, s.visible);
          _db.execute("INSERT INTO goals VALUES(?,?,1,1,1,1,'active',?,?)", [
            w,
            root,
            jsonEncode(s.visible),
            j['text'],
          ]);
        } else {
          final g = _goal(w, root);
          if (g['control'] != j['control'] || g['state'] != 'active') {
            throw _invalidDraft;
          }
          if (op == 'stop' || op == 'revoke' || op == 'correct') {
            _db.execute(
              "UPDATE sessions SET state='cancelled' WHERE work=? AND goal=? AND state='running'",
              [w, root],
            );
            _db.execute(
              'UPDATE goals SET control=control+1,target=target+?,permission=permission+?,state=?,goal=? WHERE work=? AND id=?',
              [
                op == 'correct' ? 1 : 0,
                op == 'revoke' ? 1 : 0,
                op == 'correct' ? 'active' : op,
                j['text'] ?? g['goal'],
                w,
                root,
              ],
            );
          }
          if (op == 'reselect') {
            _db.execute(
              'UPDATE goals SET round=round+1,control=control+1 WHERE work=? AND id=?',
              [w, root],
            );
          }
          if (op == 'cancel' || op == 'retry') {
            final a = _authorSession(w, root, j['session']);
            if (['cancelled', 'superseded'].contains(a['state'])) {
              throw _invalidDraft;
            }
            _db.execute(
              'UPDATE sessions SET state=? WHERE work=? AND goal=? AND id=?',
              [
                op == 'cancel' ? 'cancelled' : 'superseded',
                w,
                root,
                j['session'],
              ],
            );
          }
        }
        if ({'start', 'correct', 'add', 'retry'}.contains(op)) {
          _expected(j['revision']);
          if (lab['enabled'] != 1) throw _invalidDraft;
          final g = _goal(w, root);
          final s = _selection(w, _json(g['selection']));
          // In-flight or interrupted sessions retain their whole ceiling.
          var remaining = 32;
          for (final prior in _db.select(
            'SELECT log FROM sessions WHERE work=? AND goal=?',
            [w, root],
          )) {
            remaining -= prior['log'] == null
                ? 10
                : (_json(prior['log'])['attempts'] as List).length;
          }
          if (remaining <= 0) {
            throw const LibraryFailure('request_limit', '本目标已用完模拟请求额度。');
          }
          final basis = _basis(w, s.chapter);
          final instruction = op == 'add'
              ? "${g['goal']}\n补充：${j['text']}"
              : g['goal'];
          context = {
            'limit': remaining.clamp(1, 10),
            'root': root,
            'session': id,
            'target': g['target'],
            'permission': g['permission'],
            'selection': g['selection'],
            'revision': revision,
            'basis': basis,
            'instruction': instruction,
          };
          run = RunFile.create();
          _db.execute("INSERT INTO sessions VALUES(?,?,?,?,'running',?,NULL)", [
            w,
            root,
            id,
            g['control'],
            run!.ticket,
          ]);
        }
      }
      _db.execute('INSERT INTO control_results VALUES(?,?,?)', [
        id,
        q.fingerprint,
        jsonEncode(result),
      ]);
      return result;
    });
    checkpoint?.call('committed');
    if (run != null) {
      try {
        await _compose(w, context!, run!);
      } on Object {
        _db.execute(
          "UPDATE sessions SET state='failed' WHERE work=? AND id=? AND state='running'",
          [w, id],
        );
        rethrow;
      }
    }
    return response;
  }

  Future<void> _compose(String w, Json c, RunFile file) async {
    final String id = c['session'], root = c['root'];
    final s = _selection(w, _json(c['selection']));
    final int n = c['basis']['number'];
    final hidden = _concealed(w, n);
    bool active() =>
        _lab['enabled'] == 1 &&
        _authorSession(w, root, id)['state'] == 'running';
    final grants = <Passage>[];
    final chapters = <int, String>{};
    // Only completed chapters preceding the edit can be queried. Do not send
    // their text before a tool asks for a specific authorized range.
    for (final r in _db.select(
      'SELECT c.id,c.head,c.number,v.units FROM chapters c JOIN versions v ON v.work=c.work AND v.chapter=c.id AND v.id=c.head WHERE c.work=? AND c.number<? ORDER BY c.number DESC LIMIT 8',
      [w, n],
    )) {
      final String ch = r['id'], v = r['head'];
      final int units = r['units'];
      if (units == 0 || units > 4096) continue;
      chapters[r['number']] = ch;
      grants.add(
        Passage(
          work: w,
          chapter: r['number'],
          version: v,
          start: 0,
          end: units,
          readerVisible: true,
          transferable: true,
          load: () {
            final text = body(w, ch, v);
            return hidden.any(text.contains) ? null : text;
          },
        ),
      );
    }
    var ref = 0;
    final h = Harness(
      id: id,
      workspace: c['basis']['library'],
      revision: c['revision'],
      goal: c['instruction'],
      target: c['target'],
      permission: c['permission'],
      selection: s,
      room: ReadingRoom(w, n, grants),
      now: () => 0,
      deadline: 10000,
      enabled: active,
      newReference: () => 'pin-${++ref}',
      skills: methods,
      maxSteps: 16,
      maxTools: 12,
      model: _offline(w, ModelRole.discussion),
    );
    final ledger = RunLedger.create(
      scope: Delegation.scopeOf(h),
      now: h.now,
      file: file,
      limits: Limits(requests: c['limit']),
    );
    try {
      final team = Delegation(
        leader: h,
        ledger: ledger,
        allowDraft: true,
        allowed: !h.goal.contains('禁止委派'),
        driver: (_, role) => (script: null, model: _offline(w, role)),
      );
      final result = await h.start();
      await team.drained;
      final events = ledger.events;

      final log = {
        ..._usageLog(ledger),
        'result': result['kind'],
        'reason': ?result['reason'],
        'observations': [
          for (final e in events)
            if (e['kind'] == 'report' &&
                e['data']['report']['kind'] == 'observation')
              e['data']['report']['text'],
        ],
      };
      final sources = <Json>[
        for (final e in h.trace)
          if (e['kind'] == 'observed')
            for (final m in e['observation']['matches'] ?? [])
              {
                'id': chapters[m['chapter']],
                'version': m['version'],
                'chapter': m['chapter'],
                'start': m['start'],
                'end': m['end'],
                'digest': digest(m['quote']),
              },
      ];
      _transaction(() {
        final valid =
            active() && digest(_basis(w, s.chapter)) == digest(c['basis']);
        var count = 0;
        void save(String fragment, String origin, String run) {
          final full = s.replace(fragment);
          if (full == s.body ||
              full.trim().isEmpty ||
              hidden.any(fragment.contains)) {
            throw _invalidDraft;
          }
          final key = digest([root, id, run, fragment]);
          final last = events.lastWhere(
            (e) => e['kind'] == 'reserve' && e['run'] == run,
          )['data'];
          final proof = {
            ...c,
            'id': key,
            'fragment': fragment,
            'full': digest(full),
            'origin': origin,
            'sources': sources,
            'binding': last['binding'],
            'attempt': last['id'],
            'inputs': log['attempts'],
            'observations': log['observations'],
          };
          _db.execute('INSERT INTO manuscripts VALUES(?,?,?,?,?)', [
            w,
            root,
            id,
            key,
            _put(jsonEncode(proof)),
          ]);
          count++;
        }

        if (valid && result['kind'] == 'replace') {
          save(result['text'], '主创', id);
          for (final e in events.where((e) => e['kind'] == 'report')) {
            final r = e['data']['report'];
            if (r['kind'] == 'candidate' &&
                events.any(
                  (a) => a['kind'] == 'consumed' && a['run'] == e['run'],
                )) {
              save(r['text'], '授权试稿', e['run']);
            }
          }
        }
        _db.execute(
          "UPDATE sessions SET log=?,state=CASE WHEN state='running' THEN ? ELSE state END WHERE work=? AND goal=? AND id=?",
          [
            jsonEncode(log),
            count > 0
                ? 'done'
                : valid
                ? 'waiting'
                : 'stale',
            w,
            root,
            id,
          ],
        );
      });
    } finally {
      ledger.close();
    }
  }
}

// Deterministic fixture behind the actual Genkit mock transport. Only the
// projected turn is available here. There is no production model fallback.
OfflineDecisionModel _offline(String work, ModelRole role) =>
    OfflineDecisionModel(
      work: work,
      role: role,
      respond: (wire) async {
        final raw = wire['messages'].singleWhere(
          (m) => m['role'] == 'user',
        )['content'];
        final Json j = jsonDecode(
          raw is String ? raw : raw.map((p) => p['text']).join(),
        );
        final reply = _nextAction(j, role);
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'model': 'deepseek-flash',
              'choices': [
                {
                  'index': 0,
                  'finish_reason': 'stop',
                  'message': {
                    'role': 'assistant',
                    'content': jsonEncode(reply),
                  },
                },
              ],
              'usage': {
                'prompt_tokens': 100,
                'completion_tokens': 20,
                'total_tokens': 120,
              },
            }),
          ),
          200,
          headers: {'content-type': 'application/json'},
        );
      },
    );

Json _nextAction(Json j, ModelRole role) {
  final String goal = j['goal'], text = j['selection']['text'];
  final List history = j['history'];
  dynamic seen(String name) => history
      .where((e) => e['decision']?['name'] == name)
      .firstOrNull?['observation'];
  Json tool(String name, Json args) => {
    'kind': 'tool',
    'name': name,
    'args': args,
  };
  if (role == ModelRole.style) {
    if (seen('selection') == null) return tool('selection', {});
    return {
      'kind': 'answer',
      'text': '初读注意到选段开头的动作。',
      'refs': [seen('selection')['ref']],
    };
  }
  if (role == ModelRole.discussion) {
    if (goal.contains('伏笔') && seen('skill') == null) {
      return tool('skill', methods.last.pin);
    }
    if (goal.contains('查证') && seen('read') == null) {
      if (j['catalog'].isEmpty) return {'kind': 'ask', 'text': '没有可见的前章依据。'};
      return tool('read', j['catalog'].first);
    }
    final two = goal.contains('两版') || goal.contains('两稿');
    if (j.containsKey('collaboration') && (two || goal.contains('盲读'))) {
      if (seen('spawn') == null) {
        return {
          'kind': 'delegate',
          'name': 'spawn',
          'args': {
            'key': 'independent',
            'mode': two ? 'scoped' : 'fresh',
            'question': two ? '单独试写另一份选段。' : '最先注意到什么？',
            'purpose': '提供独立视角',
            'deliverable': two ? 'draft' : 'observation',
            'until': j['until'],
            'stop': '只交一份',
            'refs': [],
            'preset': null,
          },
        };
      }
      if (seen('wait') == null) {
        return {
          'kind': 'delegate',
          'name': 'wait',
          'args': {'key': 'collect', 'run': seen('spawn')['run']},
        };
      }
      if (seen('wait')['report'] == null) {
        return {'kind': 'ask', 'text': '独立结果缺失。'};
      }
    }
  }
  if (seen('read')?['gap'] != null) return {'kind': 'ask', 'text': '缺少可见依据。'};
  if (goal.contains('明日再拆信') && text.contains('信封')) {
    return {'kind': 'replace', 'text': '林舟决定明日再拆信。城北发生火灾。', 'refs': []};
  }
  final short = text.replaceAll(RegExp('非常|十分|有些|慢慢地|轻轻地'), '');
  final alternate = role == ModelRole.edit || goal.contains('补充：');
  final fragment = text.contains('门')
      ? (alternate
            ? '门外传来轻轻的叩响。'
            : text == '门响了。'
            ? '有人叩门。'
            : '门响了。')
      : alternate
      ? '片刻后，$text'
      : short != text && short.trim().isNotEmpty
      ? short
      : '$text一切又静了下来。';
  return {
    'kind': 'replace',
    'text': fragment,
    'refs': [if (seen('read') != null) seen('read')['matches'].first['ref']],
  };
}

Json _usageLog(RunLedger ledger) {
  final events = ledger.events, charges = ledger.charges;
  return {
    'actions': [
      for (final e in events)
        if (e['kind'] == 'tool') e['data']['name'],
    ],
    'attempts': [
      for (final e in events)
        if (e['kind'] == 'reserve')
          {
            'id': e['data']['id'],
            'role': e['data']['binding']['role']['role'],
            'wire': e['data']['wire'],
          },
    ],
    'known': charges
        .where((e) => e['status'] == 'settled')
        .fold<int>(0, (a, b) => a + (b['cost'] as int)),
    'unknown': charges.where((e) => e['status'] == 'unknown').length,
    'observations': <String>[],
  };
}
