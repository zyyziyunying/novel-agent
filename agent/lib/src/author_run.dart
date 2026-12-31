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
                'SELECT id,state,log,context,dialog FROM sessions WHERE work=? AND goal=? ORDER BY rowid DESC',
                [w, g['id']],
              ))
                {
                  'id': a['id'],
                  ..._sessionView(a['id'], _json(a['context'])),
                  'state': a['state'],
                  'dialog': jsonDecode(a['dialog']),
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
        'cited',
        'reports',
        'received',
        'selectionCited',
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
    bool background = false,
    HistorySelection? history,
  }) async {
    _labOnly();
    final j = q.data, w = q.work, id = q.id, op = q.op;
    if (_checkpoints && _siteId != _lab['id']) throw _archived;
    String? allocated;
    final root = op == 'start' ? id : j['root'] as String?;
    if (history != null &&
        (op != 'start' ||
            history._page._store != this ||
            history._page._request.fingerprint != q.fingerprint)) {
      throw _invalidDraft;
    }
    final fp = history == null
        ? q.fingerprint
        : digest([q.fingerprint, history._ticket]);
    _AuthorTurn? created;
    _AuthorTurn? continuing;
    late Json response;
    try {
      response = _transaction(() {
        _requireWork(w);
        final old = _db.select(
          'SELECT * FROM control_results WHERE request=?',
          [id],
        ).firstOrNull;
        if (old != null) {
          if (old['fp'] != fp) throw _requestConflict;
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
              "UPDATE sessions SET state='cancelled' WHERE state IN ('running','waiting','retryable')",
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
                "UPDATE sessions SET state='cancelled' WHERE work=? AND goal=? AND state IN ('running','waiting','retryable')",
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
            if (op == 'cancelChild' && _checkpoints) {
              _cancelInvestigation(
                CheckpointRef(w, root, j['session']),
                j['run'],
                id,
              );
              result.addAll({'session': j['session'], 'run': j['run']});
            } else if (op == 'cancelChild') {
              final a = _authorSession(w, root, j['session']);
              final t = _turns[j['session']];
              if (t == null ||
                  a['state'] != 'running' ||
                  !t.children.any((x) => x['run'] == j['run'])) {
                throw _invalidDraft;
              }
              t.ledger.cancel(t.h.id, 'author/$id', j['run']);
            }
            if (op == 'wake' || op == 'resume') {
              _expected(j['revision']);
              final a = _authorSession(w, root, j['session']);
              final t = _turns[j['session']];
              final prior = _json(a['context']);
              if (lab['enabled'] != 1 ||
                  t == null ||
                  t.running ||
                  a['state'] != (op == 'wake' ? 'waiting' : 'retryable') ||
                  prior['target'] != g['target'] ||
                  !_historyCurrent(w, prior, t.hidden) ||
                  digest(_basis(w, t.h.selection.chapter)) !=
                      digest(prior['basis'])) {
                throw _invalidDraft;
              }
              if (_blocked(t.hidden, j['text'])) throw _visibility;
              if (digest(_narrow(prior['grants'], j)) !=
                  digest(prior['grants'])) {
                throw const LibraryFailure('change_scope', '收紧权限请使用补充另拟或更正目标。');
              }
              continuing = t;
              result['session'] = t.h.id;
              _db.execute(
                "UPDATE sessions SET state='running',log=NULL,dialog=? WHERE work=? AND goal=? AND id=?",
                [
                  jsonEncode([
                    ...t.dialog,
                    if (op == 'wake') {'author': j['text']},
                  ]),
                  w,
                  root,
                  t.h.id,
                ],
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
            var remaining = 32;
            for (final prior in _db.select(
              'SELECT context,log,state FROM sessions WHERE work=? AND goal=?',
              [w, root],
            )) {
              final frozen = _json(prior['context']);
              if (_checkpoints) {
                remaining -= _checkpointCost(w, frozen, prior['state']);
                continue;
              }
              remaining -=
                  prior['log'] == null ||
                      (['waiting', 'retryable'].contains(prior['state']) &&
                          _turns.containsKey(frozen['session']))
                  ? frozen['limit'] as int
                  : (_json(prior['log'])['attempts'] as List).length;
            }
            if (remaining <= 0) {
              throw const LibraryFailure('request_limit', '本目标已用完模拟请求额度。');
            }
            final basis = _basis(w, s.chapter);
            final parent = op == 'start'
                ? null
                : j['session'] ??
                      _one(
                        'SELECT id FROM sessions WHERE work=? AND goal=? ORDER BY rowid DESC LIMIT 1',
                        [w, root],
                      )['id'];
            final row = parent == null ? null : _authorSession(w, root, parent);
            final prev = row == null ? null : _json(row['context']);
            if (prev != null &&
                op != 'correct' &&
                (prev['target'] != g['target'] ||
                    prev['permission'] != g['permission'] ||
                    digest(prev['basis']) != digest(basis))) {
              throw _invalidDraft;
            }
            if (op == 'add' &&
                ['cancelled', 'superseded'].contains(row?['state'])) {
              throw _invalidDraft;
            }
            final observer = prev?['observer'] ?? j['observer'];
            final answers = [
              if (row != null)
                for (final m in jsonDecode(row['dialog']))
                  if (m['author'] != null) '回答：${m['author']}',
            ];
            final inherited = [prev?['instruction'], ...answers].join('\n');
            final instruction = switch (op) {
              'add' => "$inherited\n补充：${j['text']}",
              'retry' => inherited,
              _ => g['goal'],
            };
            if (instruction.length > 4096) {
              throw const FormatException('分支要求过长，请更正目标');
            }
            if (_blocked(_concealed(w, basis['number']), [
              instruction,
              s.visible,
              observer,
            ])) {
              throw _visibility;
            }
            final rights = _narrow(
              prev?['grants'] ?? j['grants'] ?? ['edit'],
              j,
            );
            if (observer != null) {
              rights.removeWhere(
                (k) => ['read', 'reference', 'share'].contains(k),
              );
            }
            if (history != null) history._page._check();
            final Json? inheritedHistory = prev?['history'];
            final reuse =
                (op == 'add' || op == 'retry') && inheritedHistory != null;
            final context = <String, dynamic>{
              'history':
                  ?(history?._ticket ?? (reuse ? inheritedHistory : null)),
              if (_checkpoints) ..._checkpointBinding(g),
              'limit': remaining.clamp(1, 10),
              'root': root,
              'session': id,
              'parent': parent,
              'grants': rights,
              'observer': observer,
              'target': g['target'],
              'permission': g['permission'],
              'selection': g['selection'],
              'revision': revision,
              'basis': basis,
              'instruction': instruction,
            };
            final run = RunFile.create();
            result['session'] = id;
            _db.execute(
              "INSERT INTO sessions VALUES(?,?,?,?,'running',?,?,'[]',NULL)",
              [w, root, id, g['control'], run.ticket, jsonEncode(context)],
            );
            if (_checkpoints) {
              _initializeJournal(w, context, run);
              allocated = id;
            } else {
              created = _createTurn(w, context, run);
            }
          }
        }
        _db.execute('INSERT INTO control_results VALUES(?,?,?)', [
          id,
          fp,
          jsonEncode(result),
        ]);
        return result;
      });
    } catch (_) {
      created?.ledger.close();
      rethrow;
    }
    if (allocated != null) _owners[allocated!] = 0;
    checkpoint?.call('committed');
    for (final t
        in _turns.values.where((t) => !t.running && t != continuing).toList()) {
      if (![
        'waiting',
        'retryable',
      ].contains(_authorSession(t.w, t.context['root'], t.h.id)['state'])) {
        _release(t);
      }
    }
    if (created != null || continuing != null) {
      Future<void> drive() async {
        try {
          final t = continuing ?? created!;
          _turns[t.h.id] = t;
          await _driveTurn(t, q);
        } on Object {
          if (!_closed) {
            _db.execute(
              "UPDATE sessions SET state='failed' WHERE work=? AND id=? AND state='running'",
              [w, response['session']],
            );
          }
          if (!background) rethrow;
        }
      }

      if (background) {
        unawaited(drive());
      } else {
        await drive();
      }
    }
    return response;
  }

  void _release(_AuthorTurn t) {
    _turns.remove(t.h.id);
    t.ledger.close();
  }

  Json _sessionView(String id, Json c) {
    final turn = _turns[id];
    return {
      for (final k in ['grants', 'instruction', 'observer', 'parent', 'target'])
        k: c[k],
      'continuable': turn != null && !turn.running,
      'settling': turn?.running == true,
      'children': turn?.children ?? [],
    };
  }

  _AuthorTurn _createTurn(String w, Json c, RunFile file) {
    final String id = c['session'], root = c['root'];
    final s = _selection(w, _json(c['selection']));
    final int n = c['basis']['number'];
    final hidden = _concealed(w, n);
    final List rights = c['grants'];
    final ids = <(String, int, String), String>{};
    final grants = _materials(w, c, hidden, ids: ids);
    var ref = 0;
    final h = Harness(
      id: id,
      workspace: c['basis']['library'],
      revision: c['revision'],
      goal: c['instruction'],
      target: c['target'],
      permission: c['permission'],
      selection: s,
      room: ReadingRoom(
        w,
        n,
        grants,
        observer: c['observer'],
        adopted: grants.map((g) => g.document).whereType<DocumentReference>(),
      ),
      now: () => 0,
      deadline: 10000,
      enabled: () =>
          !_closed &&
          _lab['enabled'] == 1 &&
          _authorSession(w, root, id)['state'] == 'running',
      selectionCurrent: () =>
          digest(_basis(w, s.chapter)) == digest(c['basis']) &&
          _historyCurrent(w, c, hidden),
      permits: (value) => !_blocked(hidden, value),
      canEdit: rights.contains('edit'),
      newReference: () => 'pin-${++ref}',
      skills: methods,
      allowed: [
        Tool.selection,
        Tool.skill,
        if (rights.contains('edit')) Tool.diff,
        if (rights.contains('read')) Tool.read,
        if (rights.contains('read') || rights.contains('reference'))
          Tool.search,
        if (rights.contains('memory')) Tool.knowledge,
      ],
      maxSteps: 16,
      maxTools: 12,
      model: _offline(w, ModelRole.discussion, _fixture),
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
        protectPrivateReads: true,
        allowDraft: rights.contains('draft'),
        allowed: rights.contains('delegate'),
        driver: (_, role) => (script: null, model: _offline(w, role, _fixture)),
      );
      return _AuthorTurn(
        w,
        c,
        h,
        team,
        hidden,
        RunRecords(team, sourceIds: ids),
      );
    } catch (_) {
      ledger.close();
      rethrow;
    }
  }

  Future<void> _driveTurn(_AuthorTurn t, AuthorRequest q) async {
    final h = t.h, c = t.context, w = t.w;
    final String root = c['root'];
    var retain = false;
    t.running = true;
    try {
      if (q.op == 'wake') t.dialog.add({'author': q.data['text']});
      final result = await switch (q.op) {
        'wake' => h.wake('wake/${q.id}', q.data['text']),
        'resume' => h.retry('retry/${q.id}'),
        _ => h.start(),
      };
      await t.team.drained;
      if (_closed) return;
      _transaction(() {
        final state = _authorSession(w, root, h.id)['state'];
        final valid =
            state == 'running' &&
            _lab['enabled'] == 1 &&
            digest(_basis(w, h.selection.chapter)) == digest(c['basis']) &&
            (c['history'] == null ||
                _historyCurrent(w, c, _concealed(w, c['basis']['number'])));
        final events = t.ledger.events;
        final kind = result['kind'];
        final log = <String, dynamic>{
          ..._usageLog(t.ledger),
          'result': kind,
          'reason': ?result['reason'],
          'children': t.tasks,
          'dialog': t.dialog,
        };
        var next = 'stale';
        if (valid) {
          if (kind == 'replace') {
            final candidates = <({String fragment, String origin, String run})>[
              (fragment: result['text'], origin: '主创', run: h.id),
              for (final e in events)
                if (e['kind'] == 'report' &&
                    e['data']['report']['kind'] == 'candidate' &&
                    events.any(
                      (a) => a['kind'] == 'consumed' && a['run'] == e['run'],
                    ))
                  (
                    fragment: e['data']['report']['text'],
                    origin: '授权试稿',
                    run: e['run'],
                  ),
            ];
            try {
              // Validate all fragments before saving any member of this set.
              final bodies = [
                for (final m in candidates)
                  _checkedBody(h.selection, m.fragment, t.hidden),
              ];
              for (final (i, m) in candidates.indexed) {
                _saveManuscript(t, m.run, m.origin, m.fragment, bodies[i], log);
              }
              next = 'done';
            } on LibraryFailure catch (e) {
              log['reason'] = e.code;
              next = 'failed';
            }
          } else {
            next = switch (kind) {
              'ask' || 'wait' => 'waiting',
              'answer' => 'answered',
              'stop' => 'stopped',
              _ => result['retryable'] == true ? 'retryable' : 'failed',
            };
            if (result['text'] != null) {
              log['text'] = result['text'];
              t.dialog.add({'kind': kind, 'text': result['text']});
            }
          }
          final evidence = _evidence(t, h.id);
          log.addAll(evidence);
          log['observations'] = [
            for (final r in evidence['reports'])
              if (r['kind'] == 'observation') r['text'],
          ];
        }
        _db.execute(
          "UPDATE sessions SET log=?,dialog=?,state=? WHERE work=? AND goal=? AND id=?",
          [
            jsonEncode(log),
            jsonEncode(t.dialog),
            state == 'running' ? next : state,
            w,
            root,
            h.id,
          ],
        );
        retain = next == 'waiting' || next == 'retryable';
      });
    } finally {
      t.running = false;
      if (!retain) _release(t);
    }
  }

  Json _evidence(_AuthorTurn t, String run) {
    final evidence = t.records.evidenceFor(run);
    for (final key in ['sources', 'cited', 'received']) {
      evidence[key] = [for (final hit in evidence[key]) _source(t.w, hit)];
    }
    for (final report in evidence['reports']) {
      report['sources'] = [
        for (final hit in report['sources']) _source(t.w, hit),
      ];
    }
    return evidence;
  }

  void _saveManuscript(
    _AuthorTurn t,
    String run,
    String origin,
    String fragment,
    String full,
    Json log,
  ) {
    final c = t.context;
    final evidence = _evidence(t, run);
    final key = digest([c['root'], t.h.id, run, fragment]);
    final last = t.ledger.events.lastWhere(
      (e) => e['kind'] == 'reserve' && e['run'] == run,
    )['data'];
    final proof = {
      ...c,
      'id': key,
      'fragment': fragment,
      'full': digest(full),
      'origin': origin,
      ...evidence,
      'dependencies': [
        ...evidence['sources'],
        ...evidence['received'],
        for (final r in evidence['reports']) ...r['sources'],
      ],
      'binding': last['binding'],
      'attempt': last['id'],
      'inputs': [
        for (final a in log['attempts'])
          if (a['run'] == run) a,
      ],
    };
    _db.execute('INSERT INTO manuscripts VALUES(?,?,?,?,?)', [
      t.w,
      c['root'],
      t.h.id,
      key,
      _put(jsonEncode(proof)),
    ]);
  }
}

final class _AuthorTurn {
  _AuthorTurn(
    this.w,
    this.context,
    this.h,
    this.team,
    this.hidden,
    this.records,
  );
  final RunRecords records;
  final String w;
  final Json context;
  final Harness h;
  final Delegation team;
  final List<String> hidden;
  final dialog = <Json>[];
  bool running = false;
  RunLedger get ledger => team.ledger;
  List<Json> get tasks => [
    for (final j in ledger.jobs)
      {
        'run': j['run'],
        'question': j['spec']['question'],
        'mode': j['spec']['mode'],
        'state': j['revoked'] == 1 ? 'cancelled' : j['state'],
      },
  ];
  List<Json> get children =>
      tasks.where((j) => j['state'] == 'running').toList();
}

// Deterministic fixture behind the actual Genkit mock transport. Only the
// projected turn is available here. There is no production model fallback.
OfflineDecisionModel _offline(String work, ModelRole role, Decide decide) =>
    OfflineDecisionModel(
      work: work,
      role: role,
      authorSession: true,
      respond: (wire) async {
        final raw = wire['messages'].singleWhere(
          (m) => m['role'] == 'user',
        )['content'];
        final Json j = jsonDecode(
          raw is String ? raw : raw.map((p) => p['text']).join(),
        );
        final reply = await decide(j);
        if (reply['fixtureStatus'] case final int status) {
          return http.Response('{}', status);
        }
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
            'run': e['run'],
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
