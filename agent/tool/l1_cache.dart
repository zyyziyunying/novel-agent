part of 'openai_l1.dart';

// One execution right per track. Neither track can select the other's task,
// file, approval or balance. No API for supplying arbitrary live projections.
const _cacheArchive = 'docs/research/runs/2026-12-30-cache-preflight';
const _cacheRevision = 'docs/research/runs/2026-12-30-cache-fixed-04';
const _freeRevision = 'docs/research/runs/2026-12-31-cache-free-02';
const _freeGoal = '想听两位互相独立的读者的第一反应。分别带回他们注意的原句，再告诉我你采纳哪些意见、为什么。只讨论，不改稿。';
const _traceFile = 'tool/model_settings/cache-sol-fixed.json';
const _sol = OpenAiWriter.sol;
const _cacheReserve = 30720;

String _cacheName(String track, bool mock) {
  // Keep the three-arm receipt regression unreachable from live dispatch.
  if (mock && track == 'abc') return 'mock-cache-sol-abc-04';
  _require(track == 'fixed' || track == 'free', 'track');
  return '${mock ? 'mock' : 'openai'}-cache-sol-$track-${track == 'fixed' ? '04' : '02'}';
}

List<Json> _views(Json trace) {
  final events = trace['events'] as List;
  final remaining = trace['remaining'] as List;
  final first = trace['task'] as Json;
  _require(
    events.length == 4 &&
        remaining.length == 4 &&
        first['canEdit'] == false &&
        first['history'].isEmpty &&
        first['catalog'].isEmpty &&
        first['collaboration']['modes'].single == 'fresh',
    'trace',
  );
  return [
    first,
    for (var n = 1; n <= 4; n++)
      {
        ...first,
        'history': events.take(n).toList(),
        'remaining': remaining[n - 1],
      },
  ];
}

Json cachePlan(String track, {bool mock = false}) {
  final name = _cacheName(track, mock);
  final fixed = track != 'free';
  final p = pairPlan(rehearsal: true);
  final Json? trace = fixed
      ? object(jsonDecode(File(_traceFile).readAsStringSync()), {
          'task',
          'events',
          'remaining',
        })
      : null;
  final views = trace == null ? <Json>[] : _views(trace);
  final order = switch (track) {
    'abc' => ['A', 'B', 'C'],
    _ => ['C'],
  };
  // Five leader frames, plus at most two readers with two calls apiece.
  final n = fixed ? 5 : 9;
  _require(_sol.reserve(_input, _pairOutput) == _cacheReserve, 'price');
  final tasks = <Json>[];
  for (final arm in order) {
    final id = fixed ? 'fixed04/$arm/sol' : 'free02/$arm/sol';
    final task = <String, dynamic>{
      'id': id,
      'case': '$track/$arm',
      'model': _sol.id,
      'arm': arm,
      'requests': n,
      'partition': _partition(id),
      'edit': false,
      'delegate': !fixed,
      'prior': null,
      'goal': fixed ? views.first['goal'] : _freeGoal,
      'text': fixed
          ? views.first['selection']['text']
          : '老周把停电通知贴在电梯口。纸还没压平，轿厢里的灯就亮了。楼层显示屏上，慢慢浮出一个“家”字。',
    };
    if (fixed) {
      task['frames'] = [
        for (final v in views)
          _wireSeal(_cacheCount(task, v, false), arm, task['id']),
      ];
    }
    tasks.add(task);
  }
  return {
    ...p,
    'base': fixed ? '2074283' : '0d4207e',
    'mode': mock ? 'mock' : 'live',
    'batch': name,
    'track': track,
    'template': 'sol-abc-1',
    'order': order,
    'diagnostics': 'local-stages-1',
    'cacheReceiptPolicy': _cacheReceiptPolicy,
    if (fixed) 'previous': 'openai-cache-sol-fixed-03',
    if (!fixed) 'supersedes': 'openai-cache-sol-free-01',
    'connectionPolicy': {
      'scope': fixed ? 'serial-per-task' : 'serial-per-run',
      'maxConnectionsPerHost': 1,
      'idleSeconds': 15,
      'diagnostics': 'local-port-continuity-1',
    },
    'tasks': tasks,
    if (fixed) 'trace': trace,
    'dispatch': fixed ? 'frozen-leader-no-action' : 'autonomous-fresh',
    'cache': {
      if (track == 'abc') 'A': 'snapshot-implicit',
      if (track == 'abc') 'B': 'events-implicit',
      'C': 'explicit-first-four',
      'ttl': '30m',
      'isolateByArm': true,
      if (!fixed) ...{
        'isolateByRun': true,
        'readerPartitions': [
          for (final i in [1, 2]) 'novel-free02-C-sol-reader-$i',
        ],
        'reader': 'explicit-no-breakpoints',
      },
      'prewarm': false,
      'fallback': false,
    },
    'sources': {
      ...p['sources'] as Json,
      for (final f in [
        'agent/tool/l1_cache.dart',
        'agent/tool/l1_transport.dart',
        'agent/tool/l1_cache_wire.dart',
        'agent/tool/l1_cache_receipt.dart',
        'agent/lib/src/openai_explicit.dart',
        'agent/lib/src/model.dart',
        for (final part in [
          'harness',
          'ledger',
          'protocol',
          'delegation',
          'quota',
          'materials',
          'skills',
          'trial',
          'trial_plan',
          'trial_journal',
          'author_fixture',
        ])
          'agent/lib/src/harness/$part.dart',
        if (fixed) _traceFile,
      ])
        f: _hash(f),
    },
    'leaderLimit': 5,
    'maxChildren': fixed ? 0 : 2,
    'childRequests': fixed ? 0 : 2,
    'depth': fixed ? 0 : 1,
    'maxTools': fixed ? 0 : 8,
    'maxCounts': order.length * n,
    'maxGenerations': order.length * n,
    'rootMicroUsd': n * _cacheReserve,
    'maxMicroUsd': order.length * n * _cacheReserve,
    'rootSeconds': fixed ? 330 : 600,
    'batchSeconds': fixed ? order.length * 330 : 600,
  };
}

Json _frozenCache(String track, {String? archive}) {
  final directory = switch (archive) {
    '01' => _cacheArchive,
    '02' => 'docs/research/runs/2026-12-30-cache-fixed-02',
    '03' => 'docs/research/runs/2026-12-30-cache-fixed-03',
    '04' => _cacheRevision,
    null => track == 'free' ? _freeRevision : _cacheRevision,
    _ => throw const Denied('archive'),
  };
  return jsonDecode(File('$directory/$track.json').readAsStringSync());
}

void checkCacheApproval(Json plan, String line, DateTime now) {
  final track = plan['track'] as String;
  _require(track == 'free', 'retired');
  final expected = cachePlan(track);
  final a = object(jsonDecode(line), {
    'approve',
    'checkedUtc',
    'track',
    'counts',
    'generations',
    'ratesAndBalanceVerified',
    'freeCountVerified',
    'maxMicroUsd',
  });
  final at = DateTime.parse(a['checkedUtc']);
  final frozen = _frozenCache(track);
  _require(
    jsonEncode(plan) == jsonEncode(expected) &&
        jsonEncode(frozen) == jsonEncode(expected) &&
        a['approve'] == approvalId(expected) &&
        a['track'] == track &&
        a['counts'] == expected['maxCounts'] &&
        a['generations'] == expected['maxGenerations'] &&
        a['maxMicroUsd'] == expected['maxMicroUsd'] &&
        a['ratesAndBalanceVerified'] == true &&
        a['freeCountVerified'] == true &&
        at.isUtc &&
        !now.isBefore(at) &&
        now.difference(at) < const Duration(minutes: 10) &&
        now.isBefore(DateTime.parse(_expires)),
    'approval',
  );
}

Future<Json> simulateCache(bool count, Json body, int ordinal) async {
  final explicit =
      body['prompt_cache_options'] != null ||
      (body['input'] as List).any((m) => m['content'] is List);
  final base = Map.of(body)..remove('prompt_cache_key');
  final raw = await simulate(
    count,
    explicit ? restoreEvents(base, count: count) : base,
    ordinal,
    // Only the public simulation uses a scripted double-read actor.
    (view) => authorFixture(
      view['goal'] == _freeGoal ? {...view, 'goal': '双盲读'} : view,
    ),
  );
  if (!count) {
    raw['prompt_cache_options'] = {
      'mode': explicit ? 'explicit' : 'implicit',
      'ttl': '30m',
    };
  }
  return raw;
}

// Exercise both accepted default shapes and a confirmed echo for each
// implicit arm during the fixed public rehearsal only.
Future<Json> _fixedFixture(bool count, Json body, int ordinal) async {
  final raw = await simulateCache(count, body, ordinal);
  if (!count && !body.containsKey('prompt_cache_options')) {
    switch (ordinal % 3) {
      case 1:
        raw.remove('prompt_cache_options');
      case 2:
        raw['prompt_cache_options'] = null;
    }
  }
  return raw;
}

Future<Json> rehearseCache(
  Directory dir,
  String track, {
  Reply? reply,
  int? port,
  int? timeoutMs,
  SecurityContext? loopbackTls,
}) => _batch(
  _Book(dir, cachePlan(track, mock: true)),
  loopbackTls: loopbackTls,
  key: 'fixture-only-l1',
  reply: port == null
      ? reply ?? (track != 'free' ? _fixedFixture : simulateCache)
      : null,
  port: port,
  timeoutMs: timeoutMs,
);

Json inspectCacheMock(Directory dir, String track) =>
    _Book.read(dir, true, cache: track);

Json cacheReview(Json r) {
  _require(
    r['complete'] == true && r['batch'] == _cacheName('free', r['mock']),
    'unfinished',
  );
  final item = (r['outcomes'] as List).single;
  final text = item['text'];
  _require(
    text is String &&
        text.trim().isNotEmpty &&
        !RegExp(
          r'\b(sol|astra|gpt|openai)\b|[a-f0-9]{64}/',
          caseSensitive: false,
        ).hasMatch(text),
    'identity',
  );
  return {'text': text};
}

Future<void> _cacheCommand(String command, Directory local) async {
  final parts = command.split('-'),
      track = parts[1] == 'fixed04' ? 'fixed' : 'free',
      mode = parts[2];
  if (mode == 'inspect' || mode == 'review') {
    final r = _Book.read(local, false, cache: track);
    stdout.writeln(jsonEncode(mode == 'review' ? cacheReview(r) : r));
    return;
  }
  if (mode == 'mock') {
    local.createSync();
    final r = await rehearseCache(local.createTempSync('cache-$track-'), track);
    stdout.writeln(jsonEncode(r));
    if (!r['complete']) exitCode = 1;
    return;
  }
  final p = cachePlan(track);
  if (mode == 'plan') {
    stdout.writeln(jsonEncode(p));
    return;
  }
  _require(
    command == 'cache-free02-execute' &&
        Platform.script.toFilePath() == '${_root()}/agent/tool/openai_l1.dart',
    'root',
  );
  final line = stdin.readLineSync() ?? '';
  checkCacheApproval(p, line, DateTime.now().toUtc());
  final key = Platform.environment['OPENAI_API_KEY'] ?? '';
  _require(RegExp(r'^[a-zA-Z0-9._-]{12,512}$').hasMatch(key), 'credential');
  local.createSync();
  final book = _Book(local, p, checked: jsonDecode(line)['checkedUtc']);
  await finishCacheCommand(await _batch(book, key: key));
}

// Standalone process boundary only. _batch has already frozen the session,
// flushed the journal and re-read it. Dart 3.13.7 can leave a TLS handshake
// pending after HttpClient.close(force: true) when TCP is already connected.
Future<void> finishCacheCommand(Json r) async {
  stdout.writeln(
    jsonEncode({'complete': r['complete'], 'stopped': r['stopped']}),
  );
  if (!r['complete']) {
    exitCode = 1;
    if ((r['attempts'] as List).any(
      (a) =>
          a['transport']?['phase'] == 'opening' &&
          (a['state'] == 'timeout' || a['state'] == 'unknown'),
    )) {
      await stdout.flush();
      exit(1);
    }
  }
}
