part of 'openai_l1.dart';

// All mutations happen synchronously in the single owning isolate. No await
// separates validating a balance from publishing its reservation.
final class _Book {
  _Book(this.base, this.plan, {String? checked}) {
    _require(
      base.resolveSymbolicLinksSync() == base.absolute.path,
      'directory',
    );
    try {
      File('$path.lock').createSync(exclusive: true);
    } on FileSystemException {
      throw const Denied('claimed');
    }
    _require(
      FileSystemEntity.typeSync('$path.json', followLinks: false) ==
          FileSystemEntityType.notFound,
      'claimed',
    );
    final coin = Random.secure().nextBool();
    data = {
      'plan': plan,
      'approvalId': approvalId(plan),
      'checkedUtc': checked,
      'swaps': <String, bool>{
        for (final (i, t) in (plan['tasks'] as List).indexed)
          if (i.isEven) t['case']: coin != (i ~/ 2).isEven,
      },
      'attempts': <Json>[],
      'outcomes': <Json>[],
      'stopped': null,
    };
    save();
  }
  final Directory base;
  final Json plan;
  late final Json data;
  bool get mock => plan['mode'] == 'mock';
  int get outputLimit => plan['outputPerCall'] as int;
  bool get pair => plan['batch'] == (mock ? _pairMock : _pair);
  String get path => '${base.path}/${_name(mock, pair)}';
  static String _name(bool mock, bool pair) =>
      pair ? (mock ? _pairMock : _pair) : (mock ? 'l1-public' : _pilot);
  List<Json> get rows => data['attempts'];
  List<Json> get outcomes => data['outcomes'];
  bool get stopped => data['stopped'] != null;
  final seen = <String>{};
  void save() {
    final part = File('$path.part')..createSync(exclusive: true);
    part.writeAsStringSync(
      jsonEncode({'hash': digest(data), 'data': data}),
      flush: true,
    );
    part.renameSync('$path.json');
  }

  void halt(String reason) {
    if (stopped) return;
    data['stopped'] = reason;
    save();
  }

  Json start(
    Json task,
    String run,
    String key,
    Json body, {
    required bool count,
  }) {
    _require(
      !stopped &&
          outcomes.length < plan['tasks'].length &&
          plan['tasks'][outcomes.length]['id'] == task['id'],
      'order',
    );
    final model = OpenAiWriter.values.singleWhere((m) => m.id == task['model']);
    final kind = count ? 'count' : 'generate';
    final matching = rows.where((r) => r['kind'] == kind);
    _require(
      matching.length < plan[count ? 'maxCounts' : 'maxGenerations'] &&
          matching.where((r) => r['root'] == task['id']).length <
              task['requests'] &&
          !matching.any((r) => r['key'] == key),
      'requests',
    );
    if (!count) {
      final prior = rows.singleWhere(
        (r) => r['key'] == key && r['kind'] == 'count',
      );
      _require(
        prior['state'] == 'ok' &&
            prior['inputTokens'] <= _input &&
            digest(generationBody(prior['body'], outputLimit)) == digest(body),
        'countMismatch',
      );
    }
    final reserve = count ? 0 : model.reserve(_input, outputLimit);
    _require(
      rows.fold<int>(reserve, (s, r) => s + (r['reserve'] as int)) <=
          plan['maxMicroUsd'],
      'budget',
    );
    if (pair) {
      _require(
        rows
                .where((r) => r['root'] == task['id'])
                .fold<int>(reserve, (s, r) => s + (r['reserve'] as int)) <=
            plan['rootMicroUsd'],
        'rootBudget',
      );
    }
    final row = <String, dynamic>{
      'key': key,
      'kind': kind,
      'root': task['id'],
      'run': run,
      'model': model.id,
      'reserve': reserve,
      'state': 'unknown',
      'body': body,
      'hash': digest(body),
    };
    rows.add(row);
    save();
    return row;
  }

  static Json read(
    Directory base,
    bool mock, {
    bool pair = false,
    bool archivedPair = false,
  }) {
    _require(!archivedPair || (pair && !mock), 'mode');
    final name = archivedPair ? _pairV1 : _name(mock, pair);
    _require(
      base.resolveSymbolicLinksSync() == base.absolute.path,
      'directory',
    );
    final file = File('${base.path}/$name.json');
    _require(file.resolveSymbolicLinksSync() == file.absolute.path, 'path');
    final record = jsonDecode(file.readAsStringSync());
    final data = record['data'] as Json;
    final plan = data['plan'];
    _require(
      digest(data) == record['hash'] &&
          approvalId(plan) == data['approvalId'] &&
          plan['batch'] == name &&
          plan['outputPerCall'] ==
              (pair && !archivedPair ? _pairOutput : _output) &&
          plan['mode'] == (mock ? 'mock' : 'live'),
      'integrity',
    );
    final rows = (data['attempts'] as List).cast<Json>();
    final outcomes = data['outcomes'] as List;
    var known = 0, held = 0;
    for (final r in rows) {
      _require(r['hash'] == digest(r['body']), 'wire');
      if (r['kind'] == 'generate') {
        final model = OpenAiWriter.values.singleWhere(
          (m) => m.id == r['model'],
        );
        _require(
          r['body']['max_output_tokens'] == plan['outputPerCall'] &&
              r['reserve'] ==
                  model.reserve(plan['inputPerCall'], plan['outputPerCall']),
          'wireBudget',
        );
      }
      if (r['usage'] == null) {
        held += r['reserve'] as int;
      } else {
        final m = OpenAiWriter.values.singleWhere((m) => m.id == r['model']);
        final u = m.meter(
          r['reported'],
          r['inputTokens'],
          plan['outputPerCall'],
        );
        _require(digest(u) == digest(r['usage']), 'usage');
        known += u['microUsd'] as int;
      }
    }
    final completed =
        outcomes.length == plan['tasks'].length &&
        data['stopped'] == null &&
        rows.every((r) => r['state'] == 'ok') &&
        held == 0;
    return {
      'batch': plan['batch'],
      'mock': mock,
      'manifest': digest(plan),
      'template': plan['template'],
      'outputPerCall': plan['outputPerCall'],
      'complete': completed,
      'stopped': data['stopped'] ?? (completed ? null : 'unfinished'),
      'counts': rows.where((r) => r['kind'] == 'count').length,
      'generations': rows.where((r) => r['kind'] == 'generate').length,
      'knownMicroUsd': known,
      'heldMicroUsd': held,
      'outcomes': outcomes,
      if (pair) 'assessment': _pairAssessment(data, completed),
      'swaps': data['swaps'],
      'attempts': [for (final row in rows) Map.of(row)..remove('body')],
    };
  }
}

Json inspectL1Mock(Directory dir) => _Book.read(dir, true);

Json blindReview(Json report, {bool reverse = false}) {
  _require(report['complete'] == true, 'unfinished');
  final pairs = <String, Json>{};
  for (final r in report['outcomes']) {
    final id = r['case'];
    final b =
        (report['swaps'][id] == true) != (r['model'] == OpenAiWriter.astra.id);
    final pair = pairs.putIfAbsent(id, () => {});
    final text = r['text'] as String;
    _require(
      !RegExp(
        r'\b(sol|astra|gpt|openai)\b',
        caseSensitive: false,
      ).hasMatch(text),
      'identity',
    );
    pair[b != reverse ? 'B' : 'A'] = {'kind': r['kind'], 'text': text};
  }
  return {
    for (final (i, pair) in pairs.values.indexed)
      '题${i + 1}': {'A': pair['A'], 'B': pair['B']},
  };
}
