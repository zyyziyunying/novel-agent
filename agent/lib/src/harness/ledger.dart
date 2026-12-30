import 'dart:convert';
import 'dart:io';

import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';

import 'protocol.dart';

part 'quota.dart';
part 'trial_journal.dart';

/// No path argument. A worker can only reopen a freshly allocated fixture
/// identified by its directory token and original file identity.
final class RunFile {
  RunFile._(this.token, this.identity);
  final String token, identity;
  static Directory get _base {
    final base = Directory(
      '${Directory.current.resolveSymbolicLinksSync()}/.local',
    );
    base.createSync();
    if (base.resolveSymbolicLinksSync() != base.path) {
      throw const FormatException('目录别名');
    }
    return base;
  }

  static String _check(File file) {
    if (file.resolveSymbolicLinksSync() != file.path) {
      throw const FormatException('路径别名');
    }
    final stat = Process.runSync('/usr/bin/stat', [
      if (Platform.isMacOS) ...['-f', '%d:%i:%l'] else ...['-c', '%d:%i:%h'],
      file.path,
    ]);
    final value = stat.stdout.toString().trim();
    if (stat.exitCode != 0 || !RegExp(r'^\d+:\d+:1$').hasMatch(value)) {
      throw const FormatException('文件身份无效');
    }
    return value;
  }

  factory RunFile.create() {
    final dir = _base.createTempSync('h2-run-');
    final file = File('${dir.path}/events.sqlite')..createSync(exclusive: true);
    return RunFile._(
      dir.uri.pathSegments.where((s) => s.isNotEmpty).last,
      _check(file),
    );
  }
  String get ticket => jsonEncode([token, identity]);
  factory RunFile.fromTicket(String value) {
    final parts = items(jsonDecode(value), readText);
    if (parts.length != 2 ||
        !RegExp(r'^h2-run-[a-zA-Z0-9_]+$').hasMatch(parts.first)) {
      throw const FormatException('无效的隔离目录');
    }
    return RunFile._(parts.first, parts.last);
  }
  Database _connect() {
    final file = File('${_base.path}/$token/events.sqlite');
    if (_check(file) != identity) throw const FormatException('文件身份变化');
    for (final suffix in ['-journal', '-wal', '-shm']) {
      final side = File('${file.path}$suffix');
      if (FileSystemEntity.typeSync(side.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        try {
          _check(side);
        } on FileSystemException {
          if (side.existsSync()) rethrow;
        }
      }
    }
    return sqlite3.open(file.path, mode: OpenMode.readWrite);
  }
}

final class Denied implements Exception {
  const Denied(this.reason);
  final String reason;
  @override
  String toString() => reason;
}

Json _decode(Object? value) => jsonDecode(value as String) as Json;

/// One tree per isolated SQLite database. Only short synchronous sections
/// hold a writer lock. No model call or waiting inside a transaction.
final class RunLedger {
  RunLedger._(this._db, this.now) {
    _db.execute('PRAGMA busy_timeout=5000; PRAGMA synchronous=FULL');
  }
  final Database _db;
  final int Function() now;
  factory RunLedger.create({
    required Json scope,
    required int Function() now,
    RunFile? file,
    Limits limits = const Limits(),
  }) {
    final ledger = RunLedger._(file?._connect() ?? sqlite3.openInMemory(), now);
    try {
      ledger._write(() {
        ledger._db.execute(_schema);
        ledger._db.execute('INSERT INTO root VALUES(1,?,?,0,NULL)', [
          jsonEncode(scope),
          jsonEncode(limits.json),
        ]);
      });
      return ledger;
    } catch (_) {
      ledger.close();
      rethrow;
    }
  }
  factory RunLedger.reopen(RunFile file, int Function() now) {
    final ledger = RunLedger._(file._connect(), now);
    try {
      if (ledger._db.userVersion != 201) throw const FormatException('非 H2 记录');
      ledger.scope;
      return ledger;
    } catch (_) {
      ledger.close();
      rethrow;
    }
  }
  void close() => _db.dispose();
  T _write<T>(T Function() body) {
    _db.execute('BEGIN IMMEDIATE');
    try {
      final value = body();
      _db.execute('COMMIT');
      return value;
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  Row get _root => _db.select('SELECT * FROM root').single;
  int get deadline => _caps['deadline'] as int;
  Json get scope => _decode(_root['scope']);
  Json get _caps => _decode(_root['caps']);
  String get parent => scope['root'] as String;
  List<Json> get jobs => [
    for (final row in _db.select('SELECT * FROM jobs ORDER BY rowid'))
      {...row, 'spec': _decode(row['spec'])},
  ];
  List<Json> get events => [
    for (final row in _db.select('SELECT * FROM events ORDER BY id'))
      {...row, 'data': _decode(row['data'])},
  ];
  void _event(String kind, String run, [Json data = const {}]) => _db.execute(
    'INSERT INTO events(kind,run,data) VALUES(?,?,?)',
    [kind, run, jsonEncode(data)],
  );
  Row _job(String run) =>
      _db.select('SELECT * FROM jobs WHERE run=?', [run]).firstOrNull ??
      (throw const Denied('foreignTask'));
  void _live() {
    if (_root['reason'] != null) throw const Denied('invalidated');
    if (now() >= _caps['deadline']) throw const Denied('deadline');
  }

  bool valid(String run) {
    if (_root['reason'] != null || now() >= _caps['deadline']) return false;
    if (run == parent) return true;
    final job = _job(run);
    return job['revoked'] == 0 && now() < job['deadline'];
  }

  void _require(String run) {
    _live();
    if (!valid(run)) throw const Denied('stale');
  }

  // A second attachment must not start another parent decision loop.
  // Reopening the store may deliver mail but never restarts a driver.
  void attach() => _write(() {
    _live();
    if (_db.select("SELECT 1 FROM events WHERE kind='attached'").isNotEmpty) {
      throw const Denied('attached');
    }
    _event('attached', parent, scope);
  });
  void invalidate(String reason) => _write(() {
    if (_root['reason'] != null) return;
    _db.execute('UPDATE root SET reason=?', [readText(reason)]);
    _db.execute('UPDATE jobs SET revoked=1');
    _event('invalidated', parent, {'reason': reason});
  });
  Json _once(String key, Json value, Json Function() create) {
    final fp = digest(value);
    final prior = _db.select('SELECT * FROM receipts WHERE id=?', [
      readText(key),
    ]).firstOrNull;
    if (prior != null) {
      if (prior['fp'] != fp) throw const Denied('conflict');
      return _decode(prior['reply']);
    }
    final reply = create();
    _db.execute('INSERT INTO receipts VALUES(?,?,?)', [
      key,
      fp,
      jsonEncode(reply),
    ]);
    return reply;
  }

  void _owner(String actor) {
    if (actor != parent) throw const Denied('notParent');
  }

  /// "previous" identifies a compatible conversation, never a role. A
  /// retry supersedes one execution, whereas follow-up starts a new turn.
  Json accept(
    String actor,
    String key,
    Json spec, {
    String? previous,
    bool retry = false,
  }) => _write(() {
    _owner(actor);
    return _once(
      key,
      {'op': 'accept', 'spec': spec, 'previous': previous, 'retry': retry},
      () {
        _live();
        final caps = _caps;
        if (caps['depth'] != 1) throw const Denied('depth');
        final prior = previous == null ? null : _job(previous);
        if (previous != null) {
          _require(previous);
          final old = _decode(prior!['spec']);
          if (_db.select(
                'SELECT run FROM jobs WHERE task=? ORDER BY rowid DESC LIMIT 1',
                [prior['task']],
              ).single['run'] !=
              previous) {
            throw const Denied('notLatest');
          }
          if (retry) {
            if (digest(old) != digest(spec)) throw const Denied('changedRetry');
            _db.execute('UPDATE jobs SET revoked=1 WHERE run=?', [previous]);
          } else if (prior['state'] != 'done' ||
              old['grant'] != spec['grant']) {
            throw const Denied('incompatible');
          }
        } else if (retry || _root['created'] >= caps['total']) {
          throw const Denied('delegationLimit');
        }
        final active = _db.select(
          "SELECT count(*) AS n FROM jobs WHERE state IN ('ready','running') AND revoked=0 AND deadline>?",
          [now()],
        ).single['n'];
        if (active >= caps['parallel']) throw const Denied('parallelLimit');
        if (prior == null) _db.execute('UPDATE root SET created=created+1');
        final tree = digest(scope);
        final task = prior?['task'] ?? '$tree/d${_root['created']}';
        final session = prior?['session'] ?? '$tree/s${_root['created']}';
        final turn = prior == null
            ? 1
            : (prior['turn'] as int) + (retry ? 0 : 1);
        final attempt = retry ? (prior!['attempt'] as int) + 1 : 1;
        final run = '$task/$turn/$attempt';
        final deadline = integer(spec['deadline']);
        if (deadline <= now() || deadline > caps['deadline']) {
          throw const Denied('deadline');
        }
        final receipt = {
          'task': task,
          'session': session,
          'turn': turn,
          'attempt': attempt,
          'run': run,
        };
        _db.execute("INSERT INTO jobs VALUES(?,?,?,?,?,?,?,'ready',0)", [
          run,
          task,
          session,
          turn,
          attempt,
          deadline,
          jsonEncode(spec),
        ]);
        _event(
          retry
              ? 'retry'
              : previous == null
              ? 'spawn'
              : 'followup',
          run,
          {'key': key, ...receipt, 'spec': spec},
        );
        return receipt;
      },
    );
  });

  bool claim(String run) => _write(() {
    _require(run);
    _db.execute(
      "UPDATE jobs SET state='running' WHERE run=? AND state='ready'",
      [run],
    );
    if (_db.updatedRows != 1) return false;
    _event('activated', run);
    return true;
  });

  Json cancel(String actor, String key, String run) => _write(() {
    _owner(actor);
    return _once(key, {'op': 'cancel', 'run': run}, () {
      final task = _job(run)['task'];
      _db.execute('UPDATE jobs SET revoked=1 WHERE task=?', [task]);
      _event('cancel', run);
      return {'cancelled': task};
    });
  });
  Json send(String actor, String key, String run, Json material) => _write(() {
    _owner(actor);
    return _once(key, {'op': 'send', 'run': run, 'material': material}, () {
      _require(run);
      final job = _job(run);
      if (_decode(job['spec'])['mode'] == 'fresh') throw const Denied('blind');
      final active = job['state'] == 'running';
      _event('send', run, {'material': material, 'active': active});
      return {'active': active, 'key': key};
    });
  });

  void waitFor(String actor, String key, String run) => _write(() {
    _owner(actor);
    _job(run);
    _once(key, {'op': 'wait', 'run': run}, () {
      _event('wait', run, {'key': key});
      return {'run': run};
    });
  });

  void closeRunning() => _write(() {
    _db.execute("UPDATE jobs SET revoked=1 WHERE state IN ('ready','running')");
  });

  void progress(String run, Json data) => _write(() {
    _require(run);
    if (_job(run)['state'] != 'running') throw const Denied('inactive');
    _event('progress', run, data);
  });

  /// One terminal row is also the transactional outbox. Late reports are
  /// retained for audit, never made eligible by successful delivery.
  void finish(String run, Json? report) => _write(() {
    final job = _job(run);
    final encoded = jsonEncode(report ?? {'kind': 'missing'});
    if (job['state'] == 'done') {
      if (digest(_decode(_message(run)['payload'])) !=
          digest(_decode(encoded))) {
        throw const Denied('conflict');
      }
      return;
    }
    if (job['state'] != 'running') throw const Denied('inactive');
    _db.execute("UPDATE jobs SET state='done' WHERE run=?", [run]);
    _db.execute('INSERT INTO messages VALUES(?,?,0,0,0)', [run, encoded]);
    _event(valid(run) ? 'report' : 'late', run, {
      'report': jsonDecode(encoded),
    });
  });
  Row _message(String run) =>
      _db.select('SELECT * FROM messages WHERE run=?', [run]).firstOrNull ??
      (throw const Denied('pending'));
  List<String> get inbox => [
    for (final row in _db.select(
      'SELECT run FROM messages WHERE received=1 AND used=0 ORDER BY rowid',
    ))
      row['run'] as String,
  ];
  List<String> get pending => [
    for (final row in _db.select(
      'SELECT run FROM messages WHERE ack=0 ORDER BY rowid',
    ))
      row['run'] as String,
  ];
  bool receive(String actor, String run) => _write(() {
    _owner(actor);
    final row = _message(run);
    if (row['received'] == 0) {
      _db.execute('UPDATE messages SET received=1 WHERE run=?', [run]);
      _event('received', run, {'eligible': valid(run)});
    }
    return valid(run);
  });
  void ack(String actor, String run) => _write(() {
    _owner(actor);
    if (_message(run)['received'] == 0) throw const Denied('unreceived');
    _db.execute('UPDATE messages SET ack=1 WHERE run=?', [run]);
  });
  Json? consume(String actor, String run) => _write(() {
    _owner(actor);
    final m = _message(run);
    if (m['received'] == 0 || m['used'] != 0 || !valid(run)) return null;
    _db.execute('UPDATE messages SET used=1 WHERE run=?', [run]);
    final report = _decode(m['payload']);
    _event('consumed', run);
    return report;
  });
}

const _schema = '''
PRAGMA user_version=201;
CREATE TABLE root(id INTEGER PRIMARY KEY,scope TEXT,caps TEXT,created INTEGER,reason TEXT);
CREATE TABLE jobs(run TEXT PRIMARY KEY,task TEXT,session TEXT,turn INTEGER,attempt INTEGER,deadline INTEGER,spec TEXT,state TEXT,revoked INTEGER);
CREATE TABLE receipts(id TEXT PRIMARY KEY,fp TEXT,reply TEXT);
CREATE TABLE messages(run TEXT PRIMARY KEY,payload TEXT,received INTEGER,ack INTEGER,used INTEGER);
CREATE TABLE events(id INTEGER PRIMARY KEY,kind TEXT,run TEXT,data TEXT);
CREATE TABLE charges(id TEXT PRIMARY KEY,run TEXT,task TEXT,units INTEGER,output INTEGER,cost INTEGER,status TEXT);
''';
