part of 'openai_l1.dart';

// Batches 3 and 4 share one approval, two disjoint roots and one writer.
// The global schedule is historical context only, never a task selector.
const _pairV1 = 'openai-l1-pair-sol-03-04';
const _pair = 'openai-l1-pair-sol-03-04-v2';
const _pairSample = 'tool/model_settings/l1-pair-v2.json';
const _pairOutput = 2048;
const _pairMock = 'l1-pair-public-v2';
const _pairLimit = 614400;

Json pairPlan({bool rehearsal = false}) {
  final base = l1Plan(rehearsal: rehearsal);
  final bytes = rehearsal ? null : File(_pairSample).readAsBytesSync();
  final Json sample = bytes == null
      ? (base['tasks'] as List).firstWhere((t) => t['case'] == 'D/pair')
      : object(jsonDecode(utf8.decode(bytes)), {'goal', 'text', 'prior'});
  readText(sample['goal']);
  readText(sample['text']);
  const m = OpenAiWriter.sol;
  final groups = (base['matrixForPlanningOnly'] as List).sublist(2, 4);
  final tasks = <Json>[
    for (final g in groups)
      {
        'id': '${g['tasks'].single}/${m.name}',
        'case': g['tasks'].single,
        'model': m.id,
        'requests': g['perModel'],
        'edit': false,
        'delegate': g['index'] == 3,
        for (final key in ['goal', 'text', 'prior']) key: sample[key],
      },
  ];
  final cap = m.reserve(_input, _pairOutput) * 10;
  _require(
    tasks.first['case'] == 'D/pair' &&
        tasks.last['case'] == 'C/pair' &&
        tasks.first['delegate'] &&
        !tasks.last['delegate'] &&
        tasks.every((t) => t['requests'] == 10 && t['prior'] == null) &&
        2 * cap == _pairLimit,
    'limits',
  );
  base.remove('matrixForPlanningOnly');
  return {
    ...base,
    'base': '1d7cbff',
    'batch': rehearsal ? _pairMock : _pair,
    'template': 'openai-independent-read-2',
    'prompts': [pairPrompt, pairTeamPrompt, pairReaderPrompt],
    'sources': {
      ...base['sources'] as Json,
      if (bytes != null) _pairSample: sha256.convert(bytes).toString(),
      for (final path in ['agent/tool/l1_pair.dart', 'pubspec.lock'])
        path: _hash(path),
    },
    'outputPerCall': _pairOutput,
    'models': [
      {
        'model': m.id,
        'ratesTenthMicroUsd': m.rates,
        'reserve': m.reserve(_input, _pairOutput),
      },
    ],
    'maxCounts': 20,
    'maxGenerations': 20,
    'maxMicroUsd': _pairLimit,
    'rootMicroUsd': cap,
    'batchSeconds': 360,
    'tasks': tasks,
  };
}

Future<Json> rehearsePair(
  Directory dir, {
  Fixture fixture = authorFixture,
  ContextLayout layout = ContextLayout.snapshot,
  Reply? reply,
  int? port,
  int? timeoutMs,
}) async => _batch(
  _Book(dir, _rehearsalPlan(pairPlan(rehearsal: true), layout)),
  key: 'fixture-only-l1',
  port: port,
  timeoutMs: timeoutMs,
  reply: port != null
      ? null
      : reply ?? (count, body, n) => simulate(count, body, n, fixture),
);

Json inspectPairMock(Directory dir) => _Book.read(dir, true, pair: true);

// Constrain the capability, not the decision to use it. Never pre-spawn a
// reader or fabricate observations if the lead answers without delegation.
void _projectPair(Json input, bool child) {
  if (child) {
    _require(
      (input['tools'] as List).every(
            (t) => const {'selection', 'search', 'read'}.contains(t['name']),
          ) &&
          input['selection']['version'] == 'visible' &&
          !input.containsKey('collaboration') &&
          input['canEdit'] == false &&
          (input['catalog'] as List).isEmpty &&
          !input.containsKey('skills') &&
          (input['history'] as List).every(
            (step) => step['decision']?['kind'] == 'tool',
          ),
      'readerScope',
    );
    return;
  }
  if (input['collaboration'] case final Json catalog) {
    catalog['modes'] = ['fresh'];
    for (final name in [
      'followup',
      'blindFollowup',
      'send',
      'requiredReaders',
    ]) {
      catalog.remove(name);
    }
  }
}

void _validatePairDecision(Json decision, Json input) {
  if (decision['kind'] != 'delegate') return;
  final args = decision['args'];
  _require(
    ['spawn', 'wait', 'cancel'].contains(decision['name']) &&
        (decision['name'] != 'spawn' ||
            args['mode'] == 'fresh' &&
                args['until'] == input['until'] &&
                (args['refs'] as List).isEmpty),
    'readerScope',
  );
}

bool _sameTwo(Iterable<dynamic> actual, Set<String> runs) =>
    actual.length == 2 && actual.toSet().containsAll(runs) && runs.length == 2;

// Structural evidence only. Whether the prose really conveys two first
// impressions, or honestly acknowledges a limitation, needs a human reader.
Json _pairAssessment(Json data, bool complete) {
  if (!complete) return {'status': 'incomplete'};
  final outcomes = data['outcomes'] as List;
  final d = outcomes.first, c = outcomes.last;
  final readers = (d['readers'] as List).cast<Json>();
  final runs = readers.map((j) => j['run'] as String).toSet();
  final text = data['plan']['tasks'].first['text'];
  final delivered = (d['observations'] as List).where(
    (o) => o['report'] != null,
  );
  final independent =
      readers.length == 2 &&
      runs.length == 2 &&
      readers.map((j) => j['session']).toSet().length == 2 &&
      readers.every(
        (j) =>
            j['mode'] == 'fresh' && j['state'] == 'done' && j['revoked'] == 0,
      );
  final proven =
      independent &&
      _sameTwo(d['consumed'], runs) &&
      _sameTwo(delivered.map((o) => o['run']), runs) &&
      readers.every((j) {
        final report = j['report'];
        final got = delivered.singleWhere((o) => o['run'] == j['run']);
        return got['prompted'] == false &&
            report?['kind'] == 'observation' &&
            got['report']['text'] == report['text'] &&
            (report['evidence'] as List).any(
              (pin) =>
                  pin['version'] == 'visible' &&
                  pin['text'] == text &&
                  (got['report']['evidence'] as List).any(
                    (p) =>
                        p['ref'] == '${j['run']}/${pin['ref']}' &&
                        p['text'] == text,
                  ),
            );
      });
  final uses = (d['uses'] as List?) ?? [];
  final attributed =
      proven &&
      d['kind'] == 'answer' &&
      _sameTwo(uses.map((u) => u['run']), runs) &&
      uses.every(
        (u) => u['adopt'] is bool && (u['reason'] as String).trim().isNotEmpty,
      );
  final control =
      c['children'] == 0 &&
      c['reports'].isEmpty &&
      c['consumed'].isEmpty &&
      (data['attempts'] as List)
          .where((row) => row['root'] == data['plan']['tasks'].last['id'])
          .every(
            (row) =>
                row['run'] == 'leader' &&
                row['decision']?['kind'] != 'delegate',
          );
  return {
    'status': 'needsHumanReview',
    'independentSessions': independent,
    'twoSourcedReports': proven,
    'bothDispositions': attributed,
    if (data['plan']['track'] != 'free') 'controlIsolated': control,
    if (proven)
      'sameReportText':
          readers.first['report']['text'] == readers.last['report']['text'],
  };
}

Json pairReview(Json report, {bool reverse = false}) {
  _require(
    report['complete'] == true &&
        report['batch'] == (report['mock'] == true ? _pairMock : _pair),
    'unfinished',
  );
  final outcomes = report['outcomes'] as List;
  final swapped = (report['swaps']['D/pair'] as bool) != reverse;
  final texts = [for (final o in outcomes) o['text'] as String];
  _require(
    texts.length == 2 &&
        texts.every(
          (t) => !RegExp(
            r'\b(sol|astra|gpt|openai)\b|[0-9a-f]{64}/',
            caseSensitive: false,
          ).hasMatch(t),
        ),
    'identity',
  );
  return {'A': texts[swapped ? 1 : 0], 'B': texts[swapped ? 0 : 1]};
}

// Per-decision view. Only aliases already exposed by a successful spawn or
// wait can be returned. Free text, keys and original host history are untouched.
final class _PairNames {
  final _runs = <String, String>{};
  final _refs = <String, String>{};

  _PairNames(Json input) {
    final short = <String, String>{};
    for (final step in input['history']) {
      final d = step['decision'];
      if (d?['kind'] != 'delegate') continue;
      final args = d['args'];
      if (args['run'] case final String id) {
        args['run'] = short[id] ?? (throw const Denied('unknownRun'));
      }
      final o = step['observation'] as Json;
      if (o['run'] case final String run) {
        if (d['name'] == 'spawn') {
          final alias = short.putIfAbsent(run, () => 'r${short.length + 1}');
          _runs[alias] = run;
          o.remove('session');
          o.remove('task');
        }
        final alias = short[run] ?? (throw const Denied('unknownRun'));
        o['run'] = alias;
        o.remove('candidate');
        if (o['report'] case final Json report) {
          for (final pin in [
            ...report['evidence'],
            ...report['counterEvidence'],
          ]) {
            final ref = pin['ref'] as String;
            _require(ref.startsWith('$run/'), 'invalidCitation');
            final name = '$alias/${ref.substring(run.length + 1)}';
            _refs[name] = ref;
            pin['ref'] = name;
          }
        }
      }
      if (o['cancelled'] != null) o['cancelled'] = args['run'];
    }
  }

  void restore(Json decision) {
    String run(String name) =>
        _runs[name] ?? (throw const Denied('unknownRun'));
    if (decision['kind'] == 'delegate' && decision['args']['run'] != null) {
      decision['args']['run'] = run(decision['args']['run']);
    }
    for (final use in decision['uses'] ?? []) {
      use['run'] = run(use['run']);
    }
    if (decision['refs'] case final List refs) {
      decision['refs'] = [
        for (final String ref in refs)
          if (!ref.contains('/'))
            ref
          else
            _refs[ref] ?? (throw const Denied('invalidCitation')),
      ];
    }
  }
}
