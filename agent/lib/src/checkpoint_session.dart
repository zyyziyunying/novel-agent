part of 'sqlite_library.dart';

/// Only format-7 synthetic sites accept these local operations.
final class CheckpointRef {
  const CheckpointRef(this.work, this.goal, this.session);
  final String work, goal, session;
  List<String> get _args => [work, goal, session];
}

final class _Branch {
  _Branch(this.ref, this.context, this.link, this.journal, this.replay);
  final CheckpointRef ref;
  final Json context, link;
  final _Journal journal;
  final _Replay replay;
  String get token =>
      digest([ref._args, link['generation'], replay.cursor, replay.hash]);
  bool get behind => link['cursor'] != replay.cursor;
}

// Monotonic elapsed time including suspend, comparable only on one boot.
int _ticks() {
  try {
    if (Platform.isMacOS) {
      final read = ffi.DynamicLibrary.process()
          .lookupFunction<ffi.Uint64 Function(ffi.Int32), int Function(int)>(
            'clock_gettime_nsec_np',
          );
      final ns = read(6); // CLOCK_MONOTONIC on Darwin
      if (ns > 0) return ns ~/ 1000000;
    } else if (Platform.isLinux) {
      return (double.parse(
                File('/proc/uptime').readAsStringSync().split(' ').first,
              ) *
              1000)
          .floor();
    }
  } on Object {
    throw _expired;
  }
  throw _expired;
}

String _bootKey() {
  try {
    final raw = Platform.isMacOS
        ? Process.runSync('/usr/sbin/sysctl', [
            '-n',
            'kern.bootsessionuuid',
          ]).stdout.toString()
        : File('/proc/sys/kernel/random/boot_id').readAsStringSync();
    if (RegExp(r'^[a-fA-F0-9-]{36}$').hasMatch(raw.trim())) {
      return digest(raw.trim());
    }
  } on Object {
    throw _expired;
  }
  throw _expired;
}

extension CheckpointSessions on SqliteLibrary {
  Json _checkpointBinding(Json goal) {
    final start = _ticks();
    return {
      'checkpoint': {
        'control': goal['control'],
        'epoch': _lab['epoch'],
        'start': start,
        'until': start + 10000,
        'boot': _boot ??= _bootKey(),
        'rule': projectionRule,
        'mode': 'offline-1',
      },
    };
  }

  void _initializeJournal(String w, Json c, RunFile file) {
    final journal = _Journal.open(file, create: true);
    try {
      final r = _Replay(digest(c));
      journal.append(r, _ticks(), 'start', 'lead', {
        ...c['checkpoint'],
        'limit': c['limit'],
        'work': w,
        'library': _siteId,
        'goal': c['root'],
        'session': c['session'],
        'parent': c['parent'],
        'target': c['target'],
        'permission': c['permission'],
        'grants': digest(c['grants']),
        'basis': digest(c['basis']),
        'instruction': digest(c['instruction']),
      }, boundary: _boundary);
      _db.execute('INSERT INTO checkpoint_links VALUES(?,?,?,?,?,?,0)', [
        w,
        c['root'],
        c['session'],
        r.scope,
        r.cursor,
        r.hash,
      ]);
    } finally {
      journal.close();
    }
  }

  int _checkpointCost(String w, Json c, String status) {
    final int ceiling = c['limit'];
    if (['running', 'waiting'].contains(status)) return ceiling;
    try {
      final b = _branch(CheckpointRef(w, c['root'], c['session']));
      try {
        final r = b.replay;
        return r.attempts.length + (r.hold == null ? 0 : 1);
      } finally {
        b.journal.close();
      }
    } on Object {
      return ceiling;
    }
  }

  // An author may cancel the active child during its asynchronous response.
  // Never put its eventual payload in the parent inbox.
  void _cancelInvestigation(CheckpointRef ref, String run, String request) {
    final active = _stepping[ref.session];
    final b = active ?? _branch(ref);
    try {
      if (b.ref.work != ref.work || b.ref.goal != ref.goal || b.behind) {
        throw _invalidDraft;
      }
      _validBranch(b);
      final r = b.replay;
      if (r.jobs[run]?['state'] != 'ready' ||
          r.hold != null && r.hold!['run'] != run) {
        throw _invalidDraft;
      }
      b.journal.append(r, _ticks(), 'cancelChild', run, {
        'request': request,
      }, boundary: _boundary);
      _link(b);
    } finally {
      if (active == null) b.journal.close();
    }
  }

  // Opening is an audit only. No receipt, delivery, claim or dispatch here.
  void _auditRestart() {
    for (final row in _db.select('SELECT work,goal,id FROM sessions')) {
      final ref = CheckpointRef(row['work'], row['goal'], row['id']);
      try {
        _branch(ref).journal.close();
      } on Object {
        // Preserve damaged evidence. Status and explicit recovery fail closed.
        continue;
      }
    }
  }

  _Branch _branch(CheckpointRef ref) {
    if (_closed || !_checkpoints) throw _corrupt;
    final row = _authorSession(ref.work, ref.goal, ref.session);
    final link = _one(
      'SELECT * FROM checkpoint_links WHERE work=? AND goal=? AND session=?',
      ref._args,
    );
    try {
      final c = _json(row['context']);
      _requireEvent(
        digest(c) == link['scope'] &&
            c['root'] == ref.goal &&
            c['session'] == ref.session &&
            c['basis']['work'] == ref.work &&
            c['basis']['library'] == _lab['id'],
      );
      final j = _Journal.open(RunFile.fromTicket(row['ticket']));
      try {
        return _Branch(ref, c, link, j, j.load(link));
      } catch (_) {
        j.close();
        rethrow;
      }
    } on Object {
      throw _corrupt;
    }
  }

  void _validBranch(_Branch b, {bool audit = false}) {
    if (_closed) throw _busy;
    final ref = b.ref, c = b.context, r = b.replay;
    final Json binding = c['checkpoint'];
    if (_lab['id'] != _siteId) throw _archived;
    final live = _one(
      'SELECT generation,cursor,hash FROM checkpoint_links WHERE work=? AND goal=? AND session=?',
      ref._args,
    );
    if (live.entries.any((e) => b.link[e.key] != e.value)) throw _busy;
    final now = _ticks();
    if (binding['boot'] != (_boot ??= _bootKey()) ||
        now < r.time ||
        now >= binding['until'] ||
        binding['until'] != binding['start'] + 10000) {
      throw _expired;
    }
    final row = _authorSession(ref.work, ref.goal, ref.session);
    final goal = _goal(ref.work, ref.goal);
    if (_lab['enabled'] != 1 ||
        binding['epoch'] != _lab['epoch'] ||
        binding['rule'] != projectionRule ||
        binding['mode'] != 'offline-1' ||
        goal['state'] != 'active' ||
        goal['target'] != c['target'] ||
        goal['permission'] != c['permission'] ||
        goal['selection'] != c['selection'] ||
        goal['control'] != binding['control'] ||
        row['control'] != goal['control'] ||
        (!['running', 'waiting'].contains(row['state']) &&
            !(audit && r.terminal && row['state'] == r.phase)) ||
        digest(_json(row['context'])) != r.scope ||
        digest(_basis(ref.work, c['basis']['chapter'])) != digest(c['basis'])) {
      throw _invalidDraft;
    }
    _selection(ref.work, _json(c['selection']));
    final hidden = _concealed(ref.work, c['basis']['number']);
    _verifySources(ref.work, {...c, 'dependencies': _pinsFor(r)}, hidden);
  }

  List<Json> _pinsFor(_Replay r, {String? run}) => [
    for (final v in r.refs.values)
      if (run == null || v['run'] == run)
        Map<String, dynamic>.of(v['pin'])..remove('ref'),
  ];

  Json _summary(_Branch b) {
    final r = b.replay;
    return {
      'token': b.token,
      'cursor': r.cursor,
      'linked': b.link['cursor'],
      'phase': r.hold?['sent'] == true ? 'unknown' : r.phase,
      'rebuild': r.rebuilt,
      'budget': r.budget,
      'attempts': r.attempts.length,
      'private': r.state['private'],
      'refs': r.refs.keys.toList(),
      'consumed': r.state['consumed'],
      'jobs': {for (final e in r.jobs.entries) e.key: e.value['state']},
      'ranges': r.state['projection']?['ranges'] ?? [],
      'owner': _owners[b.ref.session] == b.link['generation'],
    };
  }

  Json checkpointStatus(CheckpointRef ref) {
    final b = _branch(ref);
    try {
      final result = _summary(b);
      try {
        _validBranch(b, audit: true);
      } on LibraryFailure catch (e) {
        result['blocked'] = e.code;
      }
      if (b.replay.hold?['sent'] == true) result['blocked'] = 'unknown';
      return result;
    } finally {
      b.journal.close();
    }
  }

  // Advance only from the verified pointer. A delivery and its manuscript
  // become visible together; there is no path from here to authorDecision.
  void _link(_Branch b, {bool claim = false}) {
    final r = b.replay, ref = b.ref, l = b.link;
    final next = l['generation'] + (claim ? 1 : 0);
    _db.execute(
      '''UPDATE checkpoint_links SET cursor=?,hash=?,generation=?
      WHERE work=? AND goal=? AND session=? AND cursor=? AND hash=? AND generation=?
      AND EXISTS(SELECT 1 FROM goals WHERE work=? AND id=? AND target=? AND permission=? AND control=?)''',
      [
        r.cursor,
        r.hash,
        next,
        ...ref._args,
        l['cursor'],
        l['hash'],
        l['generation'],
        ref.work,
        ref.goal,
        b.context['target'],
        b.context['permission'],
        b.context['checkpoint']['control'],
      ],
    );
    if (_db.updatedRows != 1) throw _busy;
    final state = r.terminal
        ? r.phase
        : r.phase == 'waiting'
        ? 'waiting'
        : 'running';
    final log = <String, dynamic>{
      'attempts': r.attempts,
      'known': r.state['input'] + r.state['output'],
      'unknown': r.budget['unknown'],
      'result': r.state['result']?['kind'] ?? state,
      'text': ?r.state['result']?['text'],
      'remaining': r.budget,
      'consumed': r.state['consumed'],
    };
    if (r.phase == 'done' && b.behind) _deliverCheckpoint(b, log);
    _db.execute(
      'UPDATE sessions SET state=?,dialog=?,log=? WHERE work=? AND goal=? AND id=?',
      [state, jsonEncode(r.state['dialog']), jsonEncode(log), ...ref._args],
    );
    l.addAll({'cursor': r.cursor, 'hash': r.hash, 'generation': next});
    _boundary?.call('link');
  }

  void _deliverCheckpoint(_Branch b, Json log) {
    final c = b.context, r = b.replay;
    final Json result = r.state['result'];
    final String fragment = result['text'];
    final s = _selection(b.ref.work, _json(c['selection']));
    final full = _checkedBody(
      s,
      fragment,
      _concealed(b.ref.work, c['basis']['number']),
    );
    final key = digest([r.scope, r.hash, fragment]);
    final proof = {
      ...c,
      'id': key,
      'origin': '主创',
      'fragment': fragment,
      'full': digest(full),
      'binding': r.scope,
      'attempt': r.attempts.last['action'],
      'journal': r.hash,
      'sources': _pinsFor(r, run: 'lead'),
      'dependencies': _pinsFor(r),
      'received': [],
      'selectionCited': false,
      'cited': [for (final id in result['refs']) r.refs[id]['pin']],
      'reports': [
        for (final id in r.state['consumed'])
          {
            'run': id,
            'text': r.jobs[id]['report']['text'],
            'sources': _pinsFor(r, run: id),
            'use': (result['uses'] as List?)
                ?.where((u) => u['run'] == id)
                .firstOrNull,
          },
      ],
      'inputs': log['attempts'],
    };
    _db.execute('INSERT INTO manuscripts VALUES(?,?,?,?,?)', [
      ...b.ref._args,
      key,
      _put(jsonEncode(proof)),
    ]);
  }

  void _checkDelivery(Json row, Json c, Json proof) {
    final b = _branch(CheckpointRef(row['work'], row['goal'], row['id']));
    try {
      final r = b.replay;
      if (b.behind ||
          r.phase != 'done' ||
          proof['journal'] != r.hash ||
          r.state['result']['text'] != proof['fragment'] ||
          digest(_pinsFor(r)) != digest(proof['dependencies']) ||
          _lab['epoch'] != c['checkpoint']['epoch']) {
        throw _invalidDraft;
      }
    } finally {
      b.journal.close();
    }
  }

  /// Reconciliation never invokes a script. The owner is process-local; a
  /// receipt replay cannot grant ownership to a replacement process.
  Json restoreCheckpoint(
    CheckpointRef ref, {
    required String request,
    required String token,
  }) {
    if (!_checkpoints || _closed || _siteId != _lab['id']) throw _archived;
    final fp = digest(['recover', ref._args, token]);
    final old = _db.select('SELECT * FROM control_results WHERE request=?', [
      readText(request),
    ]).firstOrNull;
    if (old != null) {
      if (old['fp'] != fp) throw _requestConflict;
      return _json(old['data']);
    }
    if (receipt(request) != null ||
        _db.select('SELECT 1 FROM memory_runs WHERE request=?', [
          request,
        ]).isNotEmpty) {
      throw _requestConflict;
    }
    if (_stepping.containsKey(ref.session) ||
        _owners.containsKey(ref.session)) {
      throw _busy;
    }
    final b = _branch(ref);
    try {
      if (token != b.token) throw _busy;
      _validBranch(b);
      final r = b.replay;
      if (r.hold?['sent'] == true) {
        throw const LibraryFailure('unknown', '已发送的请求没有回执，保留占额并停止。');
      }
      if (r.rebuilt) b.journal.save(r);
      if (r.hold != null) {
        b.journal.append(
          r,
          _ticks(),
          'release',
          r.hold!['run'],
          {},
          boundary: _boundary,
        );
      }
      for (final j in r.jobs.entries) {
        if (j.value['state'] == 'reported') {
          b.journal.append(
            r,
            _ticks(),
            'received',
            j.key,
            {},
            boundary: _boundary,
          );
        }
      }
      final result = _transaction(() {
        _validBranch(b);
        _link(b, claim: true);
        final data = {
          'request': request,
          'op': 'recover',
          'work': ref.work,
          'root': ref.goal,
          'session': ref.session,
          'phase': r.phase,
          'cursor': r.cursor,
          'token': b.token,
          'rebuilt': r.rebuilt,
        };
        _db.execute('INSERT INTO control_results VALUES(?,?,?)', [
          request,
          fp,
          jsonEncode(data),
        ]);
        return data;
      });
      _owners[ref.session] = b.link['generation'];
      _boundary?.call('restored');
      return result;
    } finally {
      b.journal.close();
    }
  }
}
