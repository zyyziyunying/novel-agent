part of 'l0.dart';

// One fixed name per workspace. Exclusive creation of the batch lock consumes
// the batch even if the process dies before its first reservation. Each
// subsequent file is an immutable, flushed event, never a resume instruction.
final class _Journal {
  _Journal(this.base, this.mock) {
    _require(
      base.absolute.path == base.resolveSymbolicLinksSync(),
      'directory',
    );
  }
  final Directory base;
  final bool mock;
  String _previous = '';
  File _file(String event) =>
      File('${base.path}/${mock ? "mock-" : ""}$_batch.$event.json');

  void _append(String event, Json data) {
    final f = _file(event);
    final temp = File('${f.path}.part');
    _require(!_exists(event), 'claimed');
    final payload = {'event': event, 'prev': _previous, 'data': data};
    _previous = digest(payload);
    try {
      temp.createSync(exclusive: true);
    } on FileSystemException {
      throw const Denied('claimed');
    }
    temp.writeAsStringSync(
      jsonEncode({...payload, 'hash': _previous}),
      flush: true,
    );
    temp.renameSync(f.path);
  }

  void claim(Json plan, DateTime? checked) {
    // Never remove the lock. A crash at any subsequent instruction consumes
    // this batch. A .part receipt is never read as evidence of settlement.
    try {
      _file('lock').createSync(exclusive: true);
    } on FileSystemException {
      throw const Denied('claimed');
    }
    for (final event in ['start0', 'end0', 'start1', 'end1']) {
      _require(!_exists(event), 'claimed');
    }
    _append('claim', {
      'mock': mock,
      'checkedUtc': checked?.toIso8601String(),
      'plan': plan,
      'approvalId': approvalId(plan),
      'createdUtc': DateTime.now().toUtc().toIso8601String(),
    });
  }

  void reserve(int i, int spent) => _append('start$i', {
    'spentCeiling': spent,
    'reserveMicroCny': _reserve,
    'startedUtc': DateTime.now().toUtc().toIso8601String(),
  });
  void settle(int i, Json data) => _append('end$i', data);

  bool _exists(String event) =>
      FileSystemEntity.typeSync(_file(event).path, followLinks: false) !=
      FileSystemEntityType.notFound;
  Json _get(String event) {
    final f = _file(event);
    _require(
      FileSystemEntity.typeSync(f.path, followLinks: false) ==
              FileSystemEntityType.file &&
          f.resolveSymbolicLinksSync() == f.absolute.path,
      'file',
    );
    final record = jsonDecode(f.readAsStringSync()) as Json;
    final hash = record.remove('hash');
    _require(
      record['event'] == event &&
          record['prev'] == _previous &&
          digest(record) == hash,
      'integrity',
    );
    _previous = hash;
    return record['data'] as Json;
  }

  Json read() {
    _previous = '';
    final claim = _get('claim');
    final plan = claim['plan'];
    _require(
      claim['mock'] == mock &&
          plan['batch'] == _batch &&
          claim['approvalId'] == approvalId(plan),
      'identity',
    );
    var held = 0, spent = 0, estimate = 0;
    final rows = <Json>[];
    var next = true;
    for (var i = 0; i < 2; i++) {
      final start = 'start$i', end = 'end$i';
      if (!_exists(start)) {
        _require(!_exists(end), 'missingStart');
        next = false;
        continue;
      }
      final entry = _get(start);
      _require(
        next &&
            entry['spentCeiling'] == spent &&
            entry['reserveMicroCny'] == _reserve,
        'order',
      );
      final receipt = _exists(end)
          ? _get(end)
          : <String, dynamic>{'state': 'unknown'};
      final usage = receipt['usage'];
      if (usage == null) {
        held += _reserve;
      } else {
        final cost = trialMicroCny(
          usage['input'],
          usage['output'],
          cached: usage['cached'],
        );
        final ceiling = trialMicroCny(usage['input'], usage['output']);
        _require(
          cost == usage['estimateMicroCny'] &&
              ceiling == usage['ceilingMicroCny'],
          'cost',
        );
        estimate += cost;
        spent += ceiling;
      }
      next = receipt['state'] == 'ok';
      final call = plan['calls'][i];
      rows.add({
        'id': call['id'],
        'wire': call['sha256'],
        ...entry,
        ...receipt,
      });
    }
    return {
      'batch': _batch,
      'mock': mock,
      'manifest': digest(plan),
      'checkedUtc': claim['checkedUtc'],
      'complete': next && rows.length == 2 && held == 0,
      'attempts': rows,
      'estimateMicroCny': estimate,
      'spentCeilingMicroCny': spent,
      'heldMicroCny': held,
    };
  }
}
