part of 'ledger.dart';

/// Offline units only. A missing price disables simulated dispatch too.
final class Limits {
  const Limits({
    this.requests = 32,
    this.input = 1000000,
    this.output = 200000,
    this.amount = 2000000,
    this.tools = 32,
    this.parallel = 4,
    this.total = 8,
    this.depth = 1,
    this.childRequests = 8,
    this.childTools = 6,
    this.deadline = 10000,
    this.rate = 1,
    this.keepRequests = 1,
    this.keepInput = 32000,
    this.keepOutput = 8192,
    this.keepTools = 1,
  });
  final int requests,
      input,
      output,
      amount,
      tools,
      parallel,
      total,
      depth,
      childRequests,
      childTools,
      deadline;
  final int keepRequests, keepInput, keepOutput, keepTools;
  final int? rate;
  Json get json => {
    'requests': integer(requests),
    'input': integer(input),
    'output': integer(output),
    'amount': integer(amount),
    'tools': integer(tools),
    'parallel': integer(parallel),
    'total': integer(total),
    'depth': integer(depth),
    'deadline': integer(deadline),
    'childRequests': integer(childRequests),
    'childTools': integer(childTools),
    'rate': rate == null ? null : integer(rate, minimum: 1),
    'keepRequests': integer(keepRequests),
    'keepInput': integer(keepInput),
    'keepOutput': integer(keepOutput),
    'keepTools': integer(keepTools),
  };
}

extension Accounting on RunLedger {
  List<Json> get charges => [
    for (final row in _db.select('SELECT * FROM charges ORDER BY rowid'))
      {...row},
  ];

  String _activeTask(String run) {
    _require(run);
    if (run == parent) return run;
    final job = _job(run);
    if (job['state'] != 'running') throw const Denied('inactive');
    return job['task'] as String;
  }

  void toolStep(String run, String id, String name) => _write(() {
    final task = _activeTask(run);
    final child = run != parent;
    final caps = _caps;
    final rows = _db.select("SELECT task FROM charges WHERE status='tool'");
    if (rows.length + (child ? caps['keepTools'] as int : 0) >= caps['tools'] ||
        child &&
            rows.where((r) => r['task'] == task).length >= caps['childTools']) {
      throw const Denied('toolLimit');
    }
    _insert(run, task, id, 0, 0, 0, 'tool');
    _event('tool', run, {'id': id, 'name': name});
  });

  void _insert(
    String run,
    String task,
    String id,
    int units,
    int output,
    int cost,
    String status,
  ) {
    if (_db.select('SELECT 1 FROM charges WHERE id=?', [id]).isNotEmpty) {
      throw const Denied('duplicate');
    }
    _db.execute('INSERT INTO charges VALUES(?,?,?,?,?,?,?)', [
      id,
      run,
      task,
      units,
      output,
      cost,
      status,
    ]);
  }

  // Called at the final mock transport boundary. A crash from here onward
  // leaves an unknown charge, including when no response ever arrives.
  void reserve(
    String run,
    String id,
    List messages,
    int maxOutput, {
    Json binding = const {},
  }) => _write(() {
    final task = _activeTask(run);
    final caps = _caps;
    final rate = caps['rate'] as int?;
    if (rate == null) throw const Denied('unknownPrice');
    final child = run != parent;
    final inputs =
        utf8.encode(jsonEncode(messages)).length + 32 * messages.length;
    final outputs = integer(maxOutput, minimum: 1);
    // Host arithmetic must stay bounded even for a malformed fixture.
    if (rate > 1000000 ||
        outputs > 1000000 ||
        inputs > 1000000 ||
        caps.values.whereType<int>().any((n) => n > 9007199254740991) ||
        caps['keepInput'] > 100000000 ||
        caps['keepOutput'] > 100000000) {
      throw const Denied('invalidBudget');
    }
    final rows = charges.where((c) => c['status'] != 'tool').toList();
    int sum(String column) => rows.fold(0, (n, r) => n + (r[column] as int));
    int keep(String k) => child ? caps[k] as int : 0;
    if (rows.length + keep('keepRequests') >= caps['requests'] ||
        child &&
            rows.where((r) => r['task'] == task).length >=
                caps['childRequests']) {
      throw const Denied('requestLimit');
    }
    final inReserve = keep('keepInput'), outReserve = keep('keepOutput');
    if (inputs + inReserve + sum('units') > caps['input']) {
      throw const Denied('inputLimit');
    }
    if (outputs + outReserve + sum('output') > caps['output']) {
      throw const Denied('outputLimit');
    }
    final cost = (inputs + outputs) * rate;
    if (cost + sum('cost') + (inReserve + outReserve) * rate > caps['amount']) {
      throw const Denied('amountLimit');
    }
    _insert(run, task, id, inputs, outputs, cost, 'unknown');
    _event('reserve', run, {
      'id': id,
      'input': inputs,
      'output': outputs,
      'cost': cost,
      'wire': digest(messages),
      'binding': binding,
    });
  });

  void settle(String run, String id, Json usage) => _write(() {
    final row = _db.select('SELECT * FROM charges WHERE id=? AND run=?', [
      id,
      run,
    ]).single;
    if (row['status'] != 'unknown') throw const Denied('alreadySettled');
    final input = usage['inputTokens'], output = usage['outputTokens'];
    if (input == null || output == null) return;
    if (integer(input) > 1000000 || integer(output) > 1000000) {
      _db.execute("UPDATE root SET reason='overrun'");
      return;
    }
    final cost = (integer(input) + integer(output)) * (_caps['rate'] as int);
    if (input > row['units'] || output > row['output']) {
      _db.execute("UPDATE root SET reason='overrun'");
    }
    _db.execute(
      "UPDATE charges SET units=?,output=?,cost=?,status='settled' WHERE id=?",
      [input, output, cost, id],
    );
    _event('settle', run, {
      'id': id,
      'input': input,
      'output': output,
      'cost': cost,
    });
  });
}
