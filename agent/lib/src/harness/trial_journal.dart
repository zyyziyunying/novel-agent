part of 'ledger.dart';

/// Shared by all roots of one synthetic rehearsal. A ticket confers inspection
/// only. There is no path from recovery to an executor or a second attachment.
final class TrialJournal {
  TrialJournal._(this._db, this._now, this._manifest);
  final Database _db;
  final int Function() _now;
  final String _manifest;
  Json get plan => _decode(_manifest);
  String get fingerprint => digest(plan);

  factory TrialJournal.create(RunFile file, Json plan, int Function() clock) {
    final price = referenceRates['deepseek-flash']!;
    if (plan['mode'] != 'mock' ||
        plan['liveInputVerified'] != false ||
        plan['currency'] != 'CNY' ||
        plan['perMillion'] == null ||
        digest(plan['perMillion']) !=
            digest({
              'hit': price.hit,
              'miss': price.miss,
              'output': price.output,
            }) ||
        [
          'maxMicroCny',
          'inputTokens',
          'outputTokens',
          'requests',
          'batchMs',
          'callMs',
          'inputPerCall',
          'outputPerCall',
        ].any(
          (k) => plan[k] is! int || plan[k] < 0 || plan[k] > 9007199254740991,
        ) ||
        plan['inputPerCall'] > 8192 ||
        plan['outputPerCall'] > 4096 ||
        plan['live'] != false ||
        plan['retries'] != 0 ||
        plan['model'] != 'deepseek-flash' ||
        plan['price'] != referencePriceVersion ||
        plan['inputBound'] != 'mock-wire-utf8-v1') {
      throw const Denied('policy');
    }
    final db = file._connect();
    final j = TrialJournal._(db, clock, jsonEncode(plan));
    try {
      db.execute('PRAGMA synchronous=FULL');
      j._write(() {
        if (db.userVersion != 0) throw const Denied('existing');
        db.execute('''
CREATE TABLE batch(id INTEGER PRIMARY KEY, manifest TEXT NOT NULL, hash TEXT NOT NULL, stopped TEXT,checkpoint TEXT);
CREATE TABLE roots(id TEXT PRIMARY KEY, deadline INTEGER NOT NULL, outcome TEXT);
CREATE TABLE attempts(
  id TEXT PRIMARY KEY, root TEXT NOT NULL, reserved INTEGER NOT NULL,
  snapshot TEXT NOT NULL, hash TEXT NOT NULL, started INTEGER NOT NULL,
  status TEXT NOT NULL, receipt TEXT, response TEXT);
PRAGMA user_version=601;
''');
        db.execute('INSERT INTO batch VALUES(1,?,?,NULL,NULL)', [
          j._manifest,
          j.fingerprint,
        ]);
      }, creating: true);
      return j;
    } catch (_) {
      db.dispose();
      rethrow;
    }
  }

  /// Unknown rows stay fully reserved even when a writer disappears mid-send.
  static Json inspect(RunFile file) {
    final db = file._connect();
    try {
      db.execute('PRAGMA trusted_schema=OFF; PRAGMA query_only=ON; BEGIN');
      if (db.userVersion != 601) throw const Denied('format');
      final row = db.select('SELECT * FROM batch WHERE id=1').single;
      final j = TrialJournal._(db, () => 0, row['manifest']);
      if (row['hash'] != j.fingerprint) throw const Denied('manifest');
      return j.report();
    } finally {
      db.dispose();
    }
  }

  // Detect missing, reassigned or edited attempts on inspection and before
  // reusing a balance. This is an integrity check, not a trusted remote bill.
  String _checkpoint() => digest([
    for (final sql in [
      'SELECT hash,stopped FROM batch',
      'SELECT * FROM roots ORDER BY rowid',
      'SELECT * FROM attempts ORDER BY rowid',
    ])
      [for (final r in _db.select(sql)) r.values.toList()],
  ]);
  void _verify() {
    if (_db.select('SELECT checkpoint FROM batch').single['checkpoint'] !=
        _checkpoint()) {
      throw const Denied('checkpoint');
    }
  }

  T _write<T>(T Function() f, {bool creating = false}) {
    _db.execute('BEGIN IMMEDIATE');
    try {
      if (!creating) _verify();
      final result = f();
      _db.execute('UPDATE batch SET checkpoint=?', [_checkpoint()]);
      _db.execute('COMMIT');
      return result;
    } catch (_) {
      if (!_db.autocommit) _db.execute('ROLLBACK');
      rethrow;
    }
  }

  void close() => _db.dispose();
  String? get stopped =>
      _db.select('SELECT stopped FROM batch').single['stopped'];
  void _stop(String reason) =>
      _db.execute('UPDATE batch SET stopped=coalesce(stopped,?)', [reason]);
  void halt(String reason) => _write(() => _stop(reason));

  void _guard() {
    final row = _db.select('SELECT * FROM batch').single;
    if (row['manifest'] != _manifest || row['hash'] != fingerprint) {
      throw const Denied('manifest');
    }
    if (row['stopped'] != null) throw const Denied('stopped');
    if (_now() >= plan['batchMs']) throw const Denied('batchDeadline');
  }

  Json _task(String id) => (plan['tasks'] as List).cast<Json>().firstWhere(
    (t) => t['id'] == id,
    orElse: () => throw const Denied('task'),
  );
  int begin(String id) => _write(() {
    _guard();
    final task = _task(id);
    final n = _db.select('SELECT * FROM roots');
    if (n.any((r) => r['outcome'] == null) ||
        n.length >= plan['tasks'].length ||
        plan['tasks'][n.length]['id'] != id) {
      throw const Denied('order');
    }
    final deadline = (_now() + integer(task['rootMs'])).clamp(
      0,
      plan['batchMs'] as int,
    );
    _db.execute('INSERT INTO roots VALUES(?,?,NULL)', [id, deadline]);
    return deadline;
  });
  int remaining(String id) {
    final row = _db.select(
      'SELECT deadline FROM roots WHERE id=? AND outcome IS NULL',
      [id],
    ).single;
    return (row['deadline'] as int) - _now();
  }

  /// All ceilings count in-flight requests. Each slot holds the entire
  /// per-request input allowance; no cache hit is assumed at admission.
  void reserve(String root, String id, Json snapshot) => _write(() {
    _guard();
    final p = plan;
    final task = _task(root);
    final input = integer(p['inputPerCall']),
        output = integer(p['outputPerCall']);
    final cap = trialMicroCny(input, output);
    if (remaining(root) <= 0) throw const Denied('rootDeadline');
    final rows = _db.select('SELECT root,id,reserved,receipt FROM attempts');
    if (rows.any((r) => r['id'] == id)) throw const Denied('duplicate');
    if (rows.where((r) => r['root'] == root).length >= task['requests'] ||
        rows.length >= p['requests']) {
      throw const Denied('requests');
    }
    if ((rows.length + 1) * input > p['inputTokens'] ||
        (rows.length + 1) * output > p['outputTokens']) {
      throw const Denied('tokens');
    }
    final held = rows.fold<int>(
      0,
      (sum, r) =>
          sum +
          (r['receipt'] == null
              ? r['reserved'] as int
              : integer(_decode(r['receipt'])['microCny'])),
    );
    if (held + cap > p['maxMicroCny']) throw const Denied('money');
    if (snapshot['bound'] > input || snapshot['bound'] <= 0) {
      throw const Denied('input');
    }
    final binding = task['bindings'][snapshot['role']];
    if (binding == null ||
        digest(binding) != snapshot['binding'] ||
        snapshot['plan'] != fingerprint) {
      throw const Denied('binding');
    }
    _db.execute('INSERT INTO attempts VALUES(?,?,?,?,?,?,?,NULL,NULL)', [
      id,
      root,
      cap,
      jsonEncode(snapshot),
      digest(snapshot),
      _now(),
      'pending',
    ]);
  });

  /// A failed or malformed attempt is terminal. Missing or conflicting counts
  /// keep the reservation. A late completion cannot release an unknown hold.
  void settle(
    String id,
    String status,
    Json? counts, {
    int? httpStatus,
    bool? modelMatched,
    String? finish,
  }) => _write(() {
    final row = _db.select('SELECT * FROM attempts WHERE id=?', [id]).single;
    if (row['status'] != 'pending') throw const Denied('settled');
    final elapsed = _now() - (row['started'] as int);
    final p = plan;
    final usage = status == 'responseModel' ? null : _validCounts(counts, p);
    final late = elapsed >= p['callMs'] || remaining(row['root']) <= 0;
    final state = late
        ? 'deadline'
        : status == 'ok' && usage == null
        ? 'usage'
        : status;
    if (state != 'ok') _stop(state);
    _db.execute(
      'UPDATE attempts SET status=?,receipt=?,response=? WHERE id=?',
      [
        state,
        usage == null || late ? null : jsonEncode(usage),
        jsonEncode({
          'http': httpStatus,
          'modelMatched': modelMatched,
          'finish': finish,
          'elapsedMs': elapsed,
        }),
        id,
      ],
    );
  });
  void finish(String root, Json outcome) => _write(() {
    if (remaining(root) <= 0) _stop('rootDeadline');
    if (_db.select(
      "SELECT id FROM attempts WHERE root=? AND status='pending'",
      [root],
    ).isNotEmpty) {
      _db.execute(
        "UPDATE attempts SET status='unknown' WHERE root=? AND status='pending'",
        [root],
      );
      _stop('pending');
    }
    if (outcome['kind'] == 'failed') _stop('invalidResult');
    _db.execute('UPDATE roots SET outcome=? WHERE id=? AND outcome IS NULL', [
      jsonEncode(
        stopped == null ? outcome : {'kind': 'failed', 'reason': stopped},
      ),
      root,
    ]);
  });

  Json report() {
    _verify();
    var held = 0, known = 0, unknown = 0, input = 0, output = 0;
    final attempts = <Json>[];
    for (final r in _db.select('SELECT * FROM attempts ORDER BY rowid')) {
      final snap = _decode(r['snapshot']);
      if (digest(snap) != r['hash'] || snap['plan'] != fingerprint) {
        throw const Denied('snapshot');
      }
      final Json? receipt = r['receipt'] == null ? null : _decode(r['receipt']);
      if (receipt == null) {
        unknown++;
        held += r['reserved'] as int;
      } else {
        known += integer(receipt['microCny']);
        input += integer(receipt['input']);
        output += integer(receipt['output']);
      }
      attempts.add({
        'id': r['id'],
        'root': r['root'],
        'hash': r['hash'],
        'role': snap['role'],
        'wire': digest(snap['body']),
        'binding': snap['binding'],
        'response': r['response'] == null ? null : _decode(r['response']),
        'bound': snap['bound'],
        'reserved': r['reserved'],
        'status': r['status'] == 'pending' ? 'unknown' : r['status'],
        'usage': receipt,
      });
    }
    final outcomes = {
      for (final r in _db.select('SELECT * FROM roots ORDER BY rowid'))
        r['id']: r['outcome'] == null
            ? {'kind': 'interrupted'}
            : _decode(r['outcome']),
    };
    return {
      'mode': 'mock',
      'live': false,
      'plan': fingerprint,
      'stopped': stopped,
      'complete':
          stopped == null &&
          unknown == 0 &&
          outcomes.length == plan['tasks'].length &&
          outcomes.values.every((v) => v['kind'] != 'interrupted'),
      'outcomes': outcomes,
      'attempts': attempts,
      'inputTokens': input,
      'outputTokens': output,
      'heldInputTokens': unknown * plan['inputPerCall'],
      'heldOutputTokens': unknown * plan['outputPerCall'],
      'knownMicroCny': known,
      'heldMicroCny': held,
      'unknown': unknown,
    };
  }
}

int trialMicroCny(int input, int output, {int cached = 0}) {
  final r = referenceRates['deepseek-flash']!;
  // Prices per million tokens expressed in hundredths, round up once per call.
  return ((input - cached) * r.miss + output * r.output) +
      (cached * (r.hit * 100).round() + 99) ~/ 100;
}

Json? _validCounts(Json? usage, Json plan) {
  if (usage == null) return null;
  final input = usage['prompt_tokens'], output = usage['completion_tokens'];
  if (input is! int ||
      output is! int ||
      input <= 0 ||
      output <= 0 ||
      input > plan['inputPerCall'] ||
      output > plan['outputPerCall'] ||
      usage['total_tokens'] is! int ||
      usage['total_tokens'] != input + output) {
    return null;
  }
  final prompt = usage['prompt_tokens_details'],
      generated = usage['completion_tokens_details'];
  if (prompt != null && prompt is! Json ||
      generated != null && generated is! Json) {
    return null;
  }
  final hit = usage['prompt_cache_hit_tokens'] ?? prompt?['cached_tokens'];
  final miss = usage['prompt_cache_miss_tokens'];
  final reasoning = generated?['reasoning_tokens'];
  if (hit != null &&
          (hit is! int ||
              hit < 0 ||
              hit > input ||
              prompt?['cached_tokens'] != null &&
                  prompt['cached_tokens'] != hit) ||
      miss != null &&
          (miss is! int ||
              miss < 0 ||
              miss > input ||
              hit != null && hit + miss != input) ||
      reasoning != null &&
          (reasoning is! int || reasoning < 0 || reasoning > output)) {
    return null;
  }
  return {
    'input': input,
    'output': output,
    'cached': hit,
    'reasoning': reasoning,
    'microCny': trialMicroCny(input, output, cached: hit ?? 0),
  };
}
