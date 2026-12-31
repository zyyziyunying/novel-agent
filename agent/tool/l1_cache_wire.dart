part of 'openai_l1.dart';

String _wireHash(Json body) =>
    sha256.convert(utf8.encode(jsonEncode(body))).toString();

Json _cacheCount(Json task, Json view, bool child) {
  final arm = task['arm'];
  _require(
    ['A', 'B', 'C'].contains(arm) &&
        task['model'] == _sol.id &&
        view['canEdit'] == false &&
        view['history'].length < (child ? 2 : 5) &&
        view['selection']['text'] == task['text'] &&
        (child
            ? view['selection']['version'] == 'visible' &&
                  !view.containsKey('collaboration') &&
                  view['catalog'].isEmpty &&
                  !view.containsKey('skills')
            : view['goal'] == task['goal'] &&
                  view['collaboration']['modes'].single == 'fresh'),
    'scope',
  );
  final b = decisionInput(
    _sol,
    view,
    child: child,
    pair: true,
    layout: arm == 'A' ? ContextLayout.snapshot : ContextLayout.events,
  );
  final count = arm == 'C' ? explicitBody(b, count: true) : b;
  _require(digest(_decodeCount(count, arm)) == digest(view), 'projection');
  return count;
}

Json _decodeCount(Json count, String arm) => simulationProjection(
  arm == 'C' ? restoreEvents(count, count: true) : count,
);

String _partition(String id, [String run = 'leader']) {
  if (id == 'free02/C/sol') {
    if (run == 'leader') return 'novel-free02-C-sol-leader';
    final reader = RegExp(r'^[a-f0-9]{64}/d([12])/1/1$').firstMatch(run);
    _require(reader != null, 'readerScope');
    return 'novel-free02-C-sol-reader-${reader!.group(1)}';
  }
  return id.startsWith('fixed04/')
      ? 'novel-abc-04-${id.replaceAll('/', '-')}'
      : id.startsWith('fixed03/')
      ? 'novel-abc-03-${id.replaceAll('/', '-')}'
      : id.startsWith('fixed02/')
      ? 'novel-abc-02-${id.replaceAll('/', '-')}'
      : 'novel-abc-01-${id.replaceAll('/', '-')}';
}

Json _cacheGeneration(
  Json count,
  String arm,
  String id, [
  String run = 'leader',
]) {
  final g = generationBody(count, _pairOutput);
  if (arm == 'C') {
    g['prompt_cache_options'] = {'mode': 'explicit'};
    checkPair(count, g);
  }
  // Generation-only cache accounting partition. Distinct across arms and
  // tracks, constant across turns. No user, workspace or credential data.
  g['prompt_cache_key'] = _partition(id, run);
  return g;
}

Json _wireSeal(Json count, String arm, String id, [String run = 'leader']) => {
  'countSha256': _wireHash(count),
  'generationSha256': _wireHash(_cacheGeneration(count, arm, id, run)),
};

void _verifyCacheRows(Json plan, List<Json> rows, {bool complete = false}) {
  final manifest = digest(plan);
  final tasks = (plan['tasks'] as List).cast<Json>();
  final counts = <String, Json>{};
  final generated = <String>{};
  final steps = <String, int>{};
  final prior = <String, Json>{};
  final identities = <String>{};
  final active = <String, String>{};
  final runSteps = <String, int>{};
  final owners = <String, String>{};
  var root = 0;
  for (final r in rows) {
    if (r['root'] != tasks[root]['id']) {
      _require(
        root < tasks.length - 1 &&
            r['root'] == tasks[root + 1]['id'] &&
            steps.containsKey(tasks[root]['id']) &&
            counts.length == generated.length,
        'rootOrder',
      );
      root++;
    }
    final t = tasks[root];
    final String arm = t['arm'], id = t['id'], run = r['run'], key = r['key'];
    final Json body = r['body'];
    final count = r['kind'] == 'count';
    final current = plan['cacheReceiptPolicy'] == _cacheReceiptPolicy;
    if (current) _verifyCacheEvidence(r, arm);
    _require(
      r['model'] == _sol.id &&
          (count || r['kind'] == 'generate') &&
          r['reserve'] == (count ? 0 : _cacheReserve) &&
          r['arm'] == arm &&
          r['manifest'] == manifest &&
          r['wireSha256'] == _wireHash(body) &&
          r['hash'] == digest(body),
      'wire',
    );
    if (plan['track'] == 'free') {
      final owner = _partition(id, run);
      _require(
        (run == 'leader'
                ? owner == t['partition']
                : plan['cache']['readerPartitions'].contains(owner)) &&
            owners.putIfAbsent(owner, () => run) == run,
        'readerScope',
      );
      if (count) {
        final used = runSteps[run] ?? 0;
        _require(
          !active.containsKey(run) &&
              used <
                  (run == 'leader'
                      ? plan['leaderLimit']
                      : plan['childRequests']),
          'requestLimit',
        );
        active[run] = key;
        runSteps[run] = used + 1;
      } else {
        _require(active.remove(run) == key, 'countMismatch');
      }
    }
    if (count) {
      final n = steps[id] ?? 0;
      _require(
        n < t['requests'] &&
            key == '$id/${n + 1}' &&
            !counts.containsKey(key) &&
            r['usage'] == null &&
            (r['state'] != 'ok' ||
                r['inputTokens'] is int &&
                    r['inputTokens'] > 0 &&
                    r['inputTokens'] <= _input),
        'count',
      );
      steps[id] = n + 1;
      final view = _decodeCount(body, arm);
      if (plan['track'] == 'free') {
        final child = run != 'leader';
        final remaining = view['remaining'];
        final cap = child ? plan['childRequests'] : plan['leaderLimit'];
        final left = cap - runSteps[run]! + 1;
        _require(
          (view['history'] as List).length == runSteps[run]! - 1 &&
              (child
                  ? !remaining.containsKey('leaderDecisions') &&
                        remaining['decisions'] == left
                  : remaining['leaderDecisions'] == left &&
                        remaining['decisions'] == t['requests'] - n),
          'requestLimit',
        );
        if (child) _projectPair(view, true);
      }
      // B/C sort data keys. Recover the host's tool argument order for
      // JSON Schema's required arrays without changing the message bytes.
      if (arm != 'A') {
        for (final Json tool in view['tools']) {
          final actual = Tool.values.byName(tool['name']);
          _require(digest(tool['args']) == digest(actual.fields), 'toolSchema');
          tool['args'] = actual.fields;
        }
      }
      final reconstructed = _cacheCount(t, view, run != 'leader');
      final seal = _wireSeal(reconstructed, arm, id, run);
      _require(
        _wireHash(body) == seal['countSha256'] &&
            digest(r['seal']) == digest(seal),
        'countMismatch',
      );
      if (plan['track'] != 'free') {
        _require(
          run == 'leader' && digest(t['frames'][n]) == digest(seal),
          'frozenFrame',
        );
      }
      final prev = prior['$id/$run'];
      if (prev != null && arm == 'A') {
        final x = simulationProjection(prev);
        final a = x.remove('history') as List;
        x.remove('remaining');
        final y = Map.of(view);
        final b = y.remove('history') as List;
        y.remove('remaining');
        _require(
          b.length > a.length &&
              digest(a) == digest(b.take(a.length).toList()) &&
              digest(x) == digest(y),
          'history',
        );
      }
      if (prev != null && arm != 'A') {
        final a = prev['input'] as List, b = body['input'] as List;
        _require(
          b.length > a.length &&
              jsonEncode(a.take(a.length - 1).toList()) ==
                  jsonEncode(b.take(a.length - 1).toList()) &&
              digest(prev['text']) == digest(body['text']),
          'history',
        );
      }
      prior['$id/$run'] = body;
      counts[key] = r;
    } else {
      final c = counts[key];
      _require(
        c != null &&
            c['state'] == 'ok' &&
            c['root'] == id &&
            c['run'] == run &&
            generated.add(key) &&
            digest(r['seal']) == digest(c['seal']) &&
            r['wireSha256'] == c['seal']['generationSha256'] &&
            (r['usage'] == null || r['inputTokens'] == c['inputTokens']),
        'countMismatch',
      );
      if (r['state'] == 'ok') {
        _require(
          r['usage'] != null &&
              r['usage']['writes'] != null &&
              (current ||
                  r['cacheMode'] == (arm == 'C' ? 'explicit' : 'implicit')) &&
              r['responseId'] is String &&
              identities.add(r['responseId']),
          'cacheMode',
        );
      }
    }
  }
  if (complete) {
    _require(
      counts.length == generated.length &&
          steps.length == tasks.length &&
          (plan['track'] == 'free' || counts.length == plan['maxCounts']),
      'incomplete',
    );
  }
}

extension _FixedReplay on _Session {
  Future<void> fixedReplay() async {
    final frames = _views(book.plan['trace']);
    final views = <Json>[];
    for (final (i, v) in frames.indexed) {
      const run = 'leader';
      guard(run, deadline);
      final id = "${task['id']}/${i + 1}";
      final body = _cacheCount(task, v, false);
      final generation = _cacheGeneration(body, task['arm'], task['id']);
      ledger.reserve(
        run,
        id,
        [body],
        book.outputLimit,
        binding: task['frames'][i],
      );
      final n = await call(run, id, v, body);
      guard(run, deadline);
      final result = await call(
        run,
        id,
        v,
        generation,
        counted: n['inputTokens'],
      );
      // Never execute answers or route proposals into the next frame.
      views.add(result['decision']);
    }
    book.outcomes.add({
      'case': task['case'],
      'model': writer.id,
      'kind': 'probe',
      'actions': views.map((v) => v['kind']).toList(),
      'totalMs': now() - start,
    });
    book.save();
  }
}
