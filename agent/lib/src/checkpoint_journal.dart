part of 'sqlite_library.dart';

// Format 7 is opt-in. H2's format 201 has no continuation protocol.
const _checkpointSchema = '''
CREATE TABLE checkpoint_links(work TEXT,goal TEXT,session TEXT,scope TEXT NOT NULL,
  cursor INTEGER NOT NULL,hash TEXT NOT NULL,generation INTEGER NOT NULL,
  PRIMARY KEY(work,goal,session),FOREIGN KEY(work,goal,session) REFERENCES sessions(work,goal,id));
PRAGMA user_version=7;
''';
const _journalSchema = '''
CREATE TABLE events(seq INTEGER PRIMARY KEY,body TEXT NOT NULL,hash TEXT NOT NULL);
CREATE TABLE head(id INTEGER PRIMARY KEY CHECK(id=1),seq INTEGER,hash TEXT);
CREATE TABLE snapshot(id INTEGER PRIMARY KEY CHECK(id=1),seq INTEGER,body TEXT);
PRAGMA user_version=202;
''';
const _corrupt = LibraryFailure(
  'checkpoint_conflict',
  '运行记录缺失、损坏或与作品指针冲突，已停止。',
);
const _archived = LibraryFailure('archived', '隔离备份仅供核账，不继承原运行的继续权。');
const _busy = LibraryFailure('checkpoint_busy', '继续权或游标已变化，请重新查看状态。');
const _expired = LibraryFailure('expired', '截止时间已过或无法验证时间依据。');

void _requireEvent(bool ok) {
  if (!ok) throw _corrupt;
}

Json _copyRecord(Json data) => _json(jsonEncode(data));

// The journal contains pins, never copies of a chapter or of a projected wire.
// All mutations, including reconstruction, pass through this reducer.
final class _Replay {
  _Replay(this.scope) : hash = scope;
  final String scope;
  int cursor = 0;
  String hash;
  bool rebuilt = false;
  final Json state = {
    'phase': 'ready',
    'events': <String, dynamic>{'lead': <Json>[]},
    'jobs': <String, dynamic>{},
    'refs': <String, dynamic>{},
    'consumed': <String>[],
    'keys': <String>[],
    'dialog': <Json>[],
    'attempts': <Json>[],
    'private': false,
    'tools': 0,
    'input': 0,
    'output': 0,
  };
  Json get jobs => state['jobs'];
  Json get refs => state['refs'];
  List get attempts => state['attempts'];
  List history(String run) => state['events'][run];
  String get phase => state['phase'];
  Json? get hold => state['hold'];
  int get time => state['time'];
  int get limit => state['limit'];
  bool get terminal =>
      ['done', 'answered', 'failed', 'stopped'].contains(phase);
  Json get budget => {
    'requests': limit - attempts.length - (hold == null ? 0 : 1),
    'input': 1000000 - state['input'] - (hold?['units'] ?? 0),
    'output': 200000 - state['output'] - (hold == null ? 0 : 2048),
    'tools': 12 - state['tools'],
    'held': hold == null ? 0 : hold!['units'] + 2048,
    'unknown': hold?['sent'] == true ? 1 : 0,
  };
  Json get snapshot => {
    ...state,
    'cursor': cursor,
    'hash': hash,
    'scope': scope,
    'remaining': budget,
  };

  void apply(Json e) {
    final String kind = e['kind'];
    final Json data = e['data'];
    final String run = e['run'];
    _requireEvent(
      e['previous'] == hash &&
          e['seq'] == cursor + 1 &&
          e['scope'] == scope &&
          e['at'] is int &&
          (cursor == 0 || e['at'] >= time),
    );
    if (cursor == 0) {
      _requireEvent(
        kind == 'start' &&
            data['limit'] >= 1 &&
            data['limit'] <= 10 &&
            e['at'] >= data['start'],
      );
    } else {
      _requireEvent(
        !terminal && (kind == 'late' || e['at'] < state['binding']['until']),
      );
    }
    state['time'] = e['at'];
    switch (kind) {
      case 'start':
        _requireEvent(cursor == 0 && run == 'lead');
        state['binding'] = data;
        state['limit'] = data['limit'];
      case 'reply':
        _requireEvent(phase == 'waiting' && hold == null && run == 'lead');
        history(run).add({'author': data['author']});
        state['dialog'].add({'author': data['author']});
        state['phase'] = 'ready';
      case 'reserve':
        _requireEvent(
          hold == null &&
              phase == 'ready' &&
              (run == 'lead' || jobs[run]?['state'] == 'ready') &&
              data['action'] == attempts.length + 1 &&
              budget['requests'] > (run == 'lead' ? 0 : 1) &&
              data['units'] > 0 &&
              data['units'] <= 32000 &&
              data['units'] <= budget['input'] &&
              budget['output'] >= 2048,
        );
        state['hold'] = {...data, 'run': run, 'sent': false};
        state['projection'] = data['projection'];
      case 'release':
        _requireEvent(hold?['sent'] == false && hold?['run'] == run);
        state.remove('hold');
      case 'sent':
        _requireEvent(hold?['sent'] == false && hold?['run'] == run);
        hold!['sent'] = true;
      case 'settle':
      case 'late':
      case 'invalid':
        _requireEvent(
          hold?['sent'] == true &&
              hold?['run'] == run &&
              data['output'] >= 0 &&
              data['output'] <= 2048,
        );
        final Json charge = state.remove('hold');
        attempts.add({...charge, 'output': data['output'], 'status': kind});
        state['input'] += charge['units'];
        state['output'] += data['output'];
        if (kind != 'settle') {
          if (kind != 'late' || jobs[run]?['state'] != 'cancelled') {
            state['phase'] = 'failed';
          }
          break;
        }
        _decision(run, data);
      case 'received':
        _requireEvent(jobs[run]?['state'] == 'reported');
        jobs[run]['state'] = 'received';
      case 'cancelChild':
        _requireEvent(
          jobs[run] != null &&
              !['consumed', 'cancelled'].contains(jobs[run]['state']),
        );
        jobs[run]['state'] = 'cancelled';
      default:
        throw _corrupt;
    }
    cursor++;
    hash = digest(e);
  }

  void _decision(String run, Json data) {
    final Json d = Decision.parse(data['decision']).data;
    final Json? o = data['observation'];
    final child = run != 'lead';
    if (o != null) {
      _requireEvent(++state['tools'] <= 12);
      if (d['kind'] == 'delegate') {
        final Json args = d['args'];
        _requireEvent(!child && !state['keys'].contains(args['key']));
        state['keys'].add(args['key']);
        final String key = o['run'];
        switch (d['name']) {
          case 'spawn':
            _requireEvent(key == 'r${jobs.length + 1}' && jobs.length < 8);
            jobs[key] = {
              'parent': run,
              'state': 'ready',
              'spec': args,
              'run': key,
            };
            state['events'][key] = <Json>[];
          case 'wait':
            _requireEvent(
              args['run'] == key &&
                  jobs[key]?['state'] == 'received' &&
                  digest(o['report']) == digest(jobs[key]['report']),
            );
            jobs[key]['state'] = 'consumed';
            state['consumed'].add(key);
          case 'cancel':
            _requireEvent(args['run'] == key && jobs[key] != null);
            jobs[key]['state'] = 'cancelled';
          default:
            throw _corrupt;
        }
      } else {
        _requireEvent(d['kind'] == 'tool');
        for (final Json pin in o['matches'] ?? []) {
          final String ref = pin['ref'];
          _requireEvent(!refs.containsKey(ref));
          refs[ref] = {'run': run, 'pin': pin};
        }
        if (data['private'] == true) state['private'] = true;
      }
      history(run).add({'decision': d, 'observation': o});
    } else if (child) {
      _requireEvent(d['kind'] == 'report' && jobs[run]['state'] == 'ready');
      jobs[run]['state'] = 'reported';
      jobs[run]['report'] = d;
    } else if (['ask', 'wait'].contains(d['kind'])) {
      state['phase'] = 'waiting';
      history(run).add({'decision': d});
      state['dialog'].add(d);
    } else {
      state['phase'] = switch (d['kind']) {
        'answer' => 'answered',
        'replace' => 'done',
        'stop' => 'stopped',
        _ => throw _corrupt,
      };
      state['result'] = d;
      for (final j in jobs.values) {
        if (!['consumed', 'cancelled'].contains(j['state'])) {
          j['state'] = 'cancelled';
        }
      }
    }
  }
}

final class _Journal {
  _Journal._(this.db);
  final Database db;
  static _Journal open(RunFile ticket, {bool create = false}) {
    final run = RunFile.fromTicket(ticket.ticket);
    final dir = Directory('${AuthorSite._base.path}/${run.token}');
    AuthorSite._real(dir);
    final file = File('${dir.path}/events.sqlite');
    if (AuthorSite._identity(file) != run.identity) throw _corrupt;
    for (final suffix in ['-wal', '-shm', '-journal']) {
      final side = File('${file.path}$suffix');
      if (FileSystemEntity.typeSync(side.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        AuthorSite._identity(side);
      }
    }
    final db = sqlite3.open(file.path, mode: OpenMode.readWrite);
    try {
      db.execute('PRAGMA synchronous=FULL; PRAGMA foreign_keys=ON');
      if (create) db.execute(_journalSchema);
      if (db.userVersion != 202) throw _corrupt;
      return _Journal._(db);
    } catch (_) {
      db.dispose();
      rethrow;
    }
  }

  void close() => db.dispose();

  _Replay load(Json link) {
    try {
      final head = db.select('SELECT * FROM head').single;
      final r = _Replay(link['scope']);
      var linked = false;
      for (final row in db.select('SELECT * FROM events ORDER BY seq')) {
        r.apply(_json(row['body']));
        _requireEvent(row['seq'] == r.cursor && row['hash'] == r.hash);
        if (r.cursor == link['cursor']) linked = r.hash == link['hash'];
      }
      _requireEvent(
        linked && head['seq'] == r.cursor && head['hash'] == r.hash,
      );
      final snapshot = db.select('SELECT * FROM snapshot').firstOrNull;
      r.rebuilt =
          snapshot?['seq'] != r.cursor ||
          snapshot?['body'] != jsonEncode(r.snapshot);
      return r;
    } on Object {
      throw _corrupt;
    }
  }

  void save(_Replay r) {
    db.execute('INSERT OR REPLACE INTO snapshot VALUES(1,?,?)', [
      r.cursor,
      jsonEncode(r.snapshot),
    ]);
  }

  void append(
    _Replay r,
    int at,
    String kind,
    String run,
    Json data, {
    void Function(String)? boundary,
  }) {
    final event = <String, dynamic>{
      'scope': r.scope,
      'seq': r.cursor + 1,
      'previous': r.hash,
      'kind': kind,
      'run': run,
      'at': at,
      'data': data,
    };
    db.execute('BEGIN IMMEDIATE');
    try {
      r.apply(event);
      db.execute('INSERT INTO events VALUES(?,?,?)', [
        r.cursor,
        jsonEncode(event),
        r.hash,
      ]);
      if (r.cursor == 1) {
        db.execute('INSERT INTO head VALUES(1,?,?)', [r.cursor, r.hash]);
      } else {
        db.execute('UPDATE head SET seq=?,hash=? WHERE seq=? AND hash=?', [
          r.cursor,
          r.hash,
          r.cursor - 1,
          event['previous'],
        ]);
        _requireEvent(db.updatedRows == 1);
      }
      boundary?.call('event/$kind');
      save(r);
      db.execute('COMMIT');
    } catch (_) {
      if (!db.autocommit) db.execute('ROLLBACK');
      rethrow;
    }
    boundary?.call('journal/$kind');
  }
}
