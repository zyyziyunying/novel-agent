part of 'openai_l1.dart';

// A different template may only be selected by a public rehearsal.
// Keep the task set, cost caps and credential boundary unchanged.
Json _rehearsalPlan(Json plan, ContextLayout layout) {
  _require(plan['mode'] == 'mock', 'mode');
  if (layout == ContextLayout.events) {
    plan['template'] = eventTemplate;
  }
  return plan;
}

typedef Fixture = Future<Json> Function(Json projection);
typedef Reply = Future<Json> Function(bool count, Json body, int ordinal);

Future<Json> rehearseL1(
  Directory directory, {
  Fixture fixture = authorFixture,
  ContextLayout layout = ContextLayout.snapshot,
  Reply? reply,
  int? port,
  int? timeoutMs,
}) async {
  final book = _Book(
    directory,
    _rehearsalPlan(l1Plan(rehearsal: true), layout),
  );
  return _batch(
    book,
    key: 'fixture-only-l1',
    port: port,
    timeoutMs: timeoutMs,
    reply: port != null
        ? null
        : reply ?? (count, body, n) => simulate(count, body, n, fixture),
  );
}

// Only public scenarios use this encoder. No scripts are reachable from
// the live transport. Exercise the same tagged-union decoder in both modes.
Future<Json> simulate(
  bool count,
  Json body,
  int ordinal, [
  Fixture fixture = authorFixture,
]) async {
  if (count) return {'object': 'response.input_tokens', 'input_tokens': 600};
  final input = simulationProjection(body);
  final d = Map<String, dynamic>.of(await fixture(input));
  final kind = d.remove('kind');
  final Json action;
  if (kind == 'tool' || kind == 'delegate') {
    final args = Map<String, dynamic>.from(d['args']);
    if (kind == 'delegate' && args['preset'] == null) args.remove('preset');
    action = {'${kind}_${d['name']}': args};
  } else {
    if (input.containsKey('collaboration') &&
        (kind == 'answer' || kind == 'replace')) {
      d.putIfAbsent('uses', () => []);
    }
    action = {kind: d};
  }
  return {
    'id': 'resp_mock_$ordinal',
    'object': 'response',
    'model': body['model'],
    'status': 'completed',
    'service_tier': 'default',
    'store': false,
    'tools': [],
    'reasoning': {'effort': 'high'},
    'output': <Json>[
      {'type': 'reasoning', 'summary': 'PRIVATE_REASONING_MARKER'},
      {
        'type': 'message',
        'role': 'assistant',
        'status': 'completed',
        'content': [
          {
            'type': 'output_text',
            'text': jsonEncode({'decision': action}),
          },
        ],
      },
    ],
    'usage': <String, dynamic>{
      'input_tokens': 600,
      'output_tokens': 100,
      'total_tokens': 700,
      'input_tokens_details': {'cached_tokens': 0, 'cache_write_tokens': 0},
      'output_tokens_details': {'reasoning_tokens': 25},
    },
  };
}

Future<Json> _batch(
  _Book book, {
  required String key,
  Reply? reply,
  int? port,
  int? timeoutMs,
  SecurityContext? loopbackTls,
}) async {
  _require(
    loopbackTls == null || (book.mock && port != null && reply == null),
    'mode',
  );
  _require(
    book.mock == (reply != null || port != null) &&
        (book.mock || timeoutMs == null),
    'mode',
  );
  final watch = Stopwatch()..start();
  int now() => watch.elapsedMilliseconds;
  for (final t in book.plan['tasks']) {
    if (book.stopped) break;
    final session = _Session(
      book,
      t,
      now,
      key,
      reply,
      port,
      timeoutMs,
      loopbackTls,
    );
    try {
      await session.run();
    } on Object catch (e) {
      book.halt(e is Denied ? e.reason : 'session');
    }
  }
  return _Book.read(book.base, book.mock, pair: book.pair, cache: book.cache);
}

final class _Session {
  _Session(
    this.book,
    this.task,
    this.now,
    this.key,
    this.reply,
    this.port,
    this.testMs,
    this.loopbackTls,
  ) : start = now(),
      writer = OpenAiWriter.values.singleWhere((m) => m.id == task['model']);
  final _Book book;
  final Json task;
  final OpenAiWriter writer;
  final int Function() now;
  final int start;
  final int? port, testMs;
  final SecurityContext? loopbackTls;
  final String key;
  final Reply? reply;
  late final RunLedger ledger;
  late final int deadline;
  bool closed = false;
  int serial = 0;
  final active = <String>{};
  final shutdown = Completer<void>();
  final clients = <HttpClient>{};
  // Each run is serial. Concurrent readers never borrow the leader's
  // client, connection history, pending timeout or another reader's socket.
  final pooled = <String, HttpClient>{};
  final localPorts = <String, int?>{};

  HttpClient newClient() {
    final client = HttpClient(context: loopbackTls)
      ..autoUncompress = false
      ..findProxy = (_) => 'DIRECT';
    clients.add(client);
    return client;
  }

  void discard(HttpClient client) {
    pooled.removeWhere((_, value) => identical(value, client));
    if (clients.remove(client)) client.close(force: true);
  }

  void freeze() {
    if (closed) return;
    closed = true;
    shutdown.complete();
    localPorts.clear();
    for (final client in clients.toList()) {
      discard(client);
    }
  }

  int left(int end) {
    final ms = min(deadline, end) - now();
    if (book.mock) return ms;
    return min(
      ms,
      DateTime.parse(
        _expires,
      ).difference(DateTime.now().toUtc()).inMilliseconds,
    );
  }

  void guard(String run, int end) {
    _require(!closed && !book.stopped, 'closed');
    _require(left(end) > 0, 'timeout');
    _require(ledger.valid(run), 'cancelled');
  }

  Future<Json> send(
    Json body,
    bool count,
    int end,
    String run,
    Json receipt,
    _Transport trace,
  ) async {
    if (book.cache != null) {
      final row = book.rows.last;
      _require(
        row['wireSha256'] == _wireHash(body) &&
            row['run'] == run &&
            row['kind'] == (count ? 'count' : 'generate'),
        'wire',
      );
    }
    final source = reply;
    if (source != null) {
      trace.enter(_Phase.fixture);
      return source(count, jsonDecode(jsonEncode(body)), book.rows.length);
    }
    final uri = Uri.parse(count ? '$_endpoint/input_tokens' : _endpoint);
    final url = port == null
        ? uri
        : Uri(
            scheme: loopbackTls == null ? 'http' : 'https',
            host: '127.0.0.1',
            port: port,
            path: uri.path,
          );
    final policy = book.plan['connectionPolicy'] as Json?;
    final client = policy == null
        ? newClient()
        : pooled[run] ??= (newClient()
            ..maxConnectionsPerHost = policy['maxConnectionsPerHost']
            ..idleTimeout = Duration(seconds: policy['idleSeconds']));
    var reusable = false;
    final timeout = Timer(
      Duration(milliseconds: left(end)),
      () => discard(client),
    );
    try {
      trace.enter(_Phase.opening, persist: true);
      guard(run, end);
      final req = await client.postUrl(url);
      if (policy != null) {
        // Only compare in memory. This is a continuity signal, not proof
        // of a TLS session, a successful handshake count or a cache hit.
        final local = req.connectionInfo?.localPort;
        final lastLocalPort = localPorts[run];
        trace.link = local == null
            ? 'unknown'
            : !localPorts.containsKey(run)
            ? 'first'
            : lastLocalPort == null
            ? 'unknown'
            : local == lastLocalPort
            ? 'same'
            : 'changed';
        localPorts[run] = local;
      }
      trace.enter(_Phase.writing);
      guard(run, end);
      req.followRedirects = false;
      req.persistentConnection = policy != null;
      req.headers.contentType = ContentType.json;
      req.headers.set('accept-encoding', 'identity');
      req.headers.set('authorization', 'Bearer $key');
      final bytes = utf8.encode(jsonEncode(body));
      req.contentLength = bytes.length;
      req.add(bytes);
      trace.enter(_Phase.awaitingHeaders, persist: true);
      guard(run, end);
      final res = await req.close();
      if (policy != null) trace.peerPersistent = res.persistentConnection;
      trace.status = res.statusCode;
      receipt['http'] = res.statusCode;
      trace.enter(_Phase.readingBody, persist: true);
      _require(res.statusCode == 200, 'http');
      final buffer = BytesBuilder(copy: false);
      await for (final chunk in res) {
        _require(buffer.length + chunk.length <= 1048576, 'oversize');
        buffer.add(chunk);
        trace.bytes = buffer.length;
      }
      trace.enter(_Phase.decodingUtf8);
      final text = utf8.decode(buffer.takeBytes());
      trace.enter(_Phase.decodingJson);
      final decoded = jsonDecode(text);
      trace.enter(_Phase.validatingEnvelope);
      _require(decoded is Json, 'envelope');
      reusable = policy != null && res.persistentConnection;
      return decoded as Json;
    } finally {
      timeout.cancel();
      if (!reusable) discard(client);
    }
  }

  Future<Json> call(
    String run,
    String id,
    Json input,
    Json body, {
    int? counted,
    _PairNames? names,
  }) async {
    final count = counted == null;
    final began = now();
    final end =
        began +
        (testMs ??
            1000 *
                (book.plan[count ? 'countSeconds' : 'generationSeconds']
                    as int));
    guard(run, end);
    final row = book.start(task, run, id, body, count: count);
    final receipt = <String, dynamic>{};
    final trace = _Transport(book, row, () => now() - began);
    var state = 'invalid';
    try {
      guard(run, end);
      final raw = await Future.any<Json>([
        send(body, count, end, run, receipt, trace),
        shutdown.future.then<Json>((_) => throw const Denied('closed')),
      ]).timeout(Duration(milliseconds: left(end)));
      guard(run, end);
      if (count) {
        trace.enter(_Phase.validatingCount);
        final n = raw['input_tokens'];
        _require(
          raw['object'] == 'response.input_tokens' &&
              raw['error'] == null &&
              n is int &&
              n > 0 &&
              n <= _input,
          'count',
        );
        receipt['inputTokens'] = n;
      } else {
        // Store only allowlisted response metadata, never partial text.
        trace.enter(_Phase.validatingIdentity);
        receipt['completion'] = completionMetadata(raw);
        final responseId = raw['id'];
        final u = raw['usage'];
        if (u is Json) {
          Json numbers(dynamic v, List<String> names) => {
            if (v is Json)
              for (final name in names)
                if (v[name] is int) name: v[name],
          };
          receipt['reported'] = {
            ...numbers(u, ['input_tokens', 'output_tokens', 'total_tokens']),
            'input_tokens_details': numbers(u['input_tokens_details'], [
              'cached_tokens',
              'cache_write_tokens',
            ]),
            'output_tokens_details': numbers(u['output_tokens_details'], [
              'reasoning_tokens',
            ]),
          };
        }
        _require(
          raw['object'] == 'response' &&
              raw['model'] == writer.id &&
              raw['service_tier'] == 'default' &&
              responseId is String &&
              RegExp(r'^resp_[A-Za-z0-9_-]{1,160}$').hasMatch(responseId) &&
              !responseId.contains(key) &&
              book.seen.add(responseId),
          'identity',
        );
        receipt['responseId'] = responseId;
        receipt['inputTokens'] = counted;
        trace.enter(_Phase.metering);
        final usage = writer.meter(u, counted, book.outputLimit);
        receipt['usage'] = usage;
        ledger.settle(run, id, {
          'inputTokens': usage['input'],
          'outputTokens': usage['output'],
        });
        if (book.cache != null) {
          trace.enter(_Phase.validatingCache);
          _cacheReceipt(raw, receipt, task['arm']);
        }
        trace.enter(_Phase.parsingDecision);
        receipt['atOutputLimit'] = usage['output'] == book.outputLimit;
        final decision = parseDecisionResponse(
          raw,
          input,
          child: run != ledger.parent,
        );
        _require(usage['output'] > usage['reasoning'], 'noVisibleTokens');
        _require(!jsonEncode(decision).contains(key), 'secret');
        if (book.pair) _validatePairDecision(decision, input);
        names?.restore(decision);
        receipt['decision'] = decision;
      }
      guard(run, end);
      state = 'ok';
      return receipt;
    } on Object catch (e) {
      state = trace.fail(e);
      throw Denied(state);
    } finally {
      if (!closed) {
        if (left(end) <= 0 || state == 'timeout') {
          // Keep only local transport observations on timeout. An unverified
          // generation remains fully reserved, including after a late reply.
          receipt.clear();
          if (trace.status != null) receipt['http'] = trace.status;
          state = trace.fail(const Denied('timeout'));
        }
        if (state == 'ok') trace.enter(_Phase.complete);
        trace.sealed = true;
        if (book.cache != null) row['transport'] = trace.snapshot;
        row.addAll({...receipt, 'state': state, 'elapsedMs': now() - began});
        if (state != 'ok') book.halt(state);
        book.save();
      }
    }
  }

  Decide driver(String session) => (input) async {
    final run = session == ledger.parent
        ? session
        : ledger.jobs.lastWhere((j) => j['session'] == session)['run']
              as String;
    final id = '${task['id']}/${++serial}';
    active.add(id);
    try {
      guard(run, deadline);
      final child = run != ledger.parent;
      // The leader sees both the shared balance and its own remaining
      // turns. Readers only see their own decision limit.
      final charges = ledger.charges;
      final spent = charges.where((r) => r['status'] != 'tool');
      final remaining = task['requests'] - spent.length;
      final job = child
          ? ledger.jobs.singleWhere((j) => j['run'] == run)
          : null;
      final used = child
          ? spent.where((r) => r['task'] == job!['task']).length
          : 0;
      final free = book.cache == 'free';
      final own = free
          ? book.rows
                .where(
                  (r) =>
                      r['root'] == task['id'] &&
                      r['kind'] == 'count' &&
                      r['run'] == run,
                )
                .length
          : 0;
      final available = free
          ? min<int>(
              remaining,
              (child ? book.plan['childRequests'] : book.plan['leaderLimit']) -
                  own,
            )
          : child
          ? min<int>(remaining - (used == 0 ? 2 : 1), 2 - used)
          : remaining;
      _require(available > 0, 'requestLimit');
      if (input['collaboration'] case final Json catalog) {
        catalog.remove('presets');
        (catalog['spawn'] as List).remove('preset');
      }
      input['remaining'] = {
        'decisions': free && !child ? remaining : available,
        if (free && !child) 'leaderDecisions': available,
        'readUnitsPerQuery': input['remaining']['readUnitsPerQuery'],
        'tools': min<int>(
          input['remaining']['tools'],
          8 - charges.where((r) => r['status'] == 'tool').length,
        ),
        if (input.containsKey('collaboration'))
          'children': 2 - ledger.jobs.map((j) => j['session']).toSet().length,
      };
      if (book.pair) _projectPair(input, child);
      final names = book.pair && input.containsKey('collaboration')
          ? _PairNames(input)
          : null;
      final split = book.plan['template'] == eventTemplate;
      _require(!split || book.mock, 'mode');
      final body = book.cache != null
          ? _cacheCount(task, input, child)
          : decisionInput(
              writer,
              input,
              child: child,
              pair: book.pair,
              layout: split ? ContextLayout.events : ContextLayout.snapshot,
            );
      if (book.mock && book.cache == null) {
        _require(
          digest(simulationProjection(body)) == digest(input),
          'projection',
        );
      }
      ledger.reserve(
        run,
        id,
        [body],
        book.outputLimit,
        binding: {
          'model': writer.id,
          'template': book.plan['template'],
          if (book.cache != null)
            ..._wireSeal(body, task['arm'], task['id'], run),
        },
      );
      final counted = await call(run, id, input, body);
      guard(run, deadline);
      final result = await call(
        run,
        id,
        input,
        book.cache != null
            ? _cacheGeneration(body, task['arm'], task['id'], run)
            : generationBody(body, book.outputLimit),
        counted: counted['inputTokens'],
        names: names,
      );
      return result['decision'] as Json;
    } on Object catch (e) {
      final reason = e is Denied ? e.reason : 'driver';
      if (!closed) book.halt(reason);
      throw Denied(reason);
    } finally {
      active.remove(id);
    }
  };

  Future<void> run() async {
    final p = book.plan;
    deadline = min(
      start + 1000 * (p['rootSeconds'] as int),
      1000 * (p['batchSeconds'] as int),
    );
    const work = 'synthetic-l1', root = 'leader';
    final String text = task['text'];
    final String? prior = task['prior'];
    final edit = task['edit'] == true;
    var index = 0;
    const before = '【选段外甲】', after = '【选段外乙】';
    final h = Harness(
      id: root,
      goal: task['goal'],
      workspace: work,
      revision: 1,
      target: 1,
      permission: 1,
      selection: Selection(
        work,
        'excerpt',
        'v2',
        before + text + after,
        before.length,
        before.length + text.length,
      ),
      room: ReadingRoom(work, 2, [
        if (prior != null)
          Passage(
            work: work,
            chapter: 1,
            version: 'v1',
            start: 0,
            end: prior.length,
            load: () => prior,
          ),
      ]),
      now: now,
      deadline: deadline,
      newReference: () => 'e${++index}',
      canEdit: edit,
      skills: methods,
      allowed: [
        Tool.selection,
        Tool.search,
        Tool.read,
        Tool.skill,
        if (edit) Tool.diff,
      ],
      enabled: () => !closed && !book.stopped,
      decide: driver(root),
      maxSteps: task['requests'],
      maxTools: p['maxTools'],
    );
    ledger = RunLedger.create(
      scope: Delegation.scopeOf(h),
      now: now,
      limits: Limits(
        requests: task['requests'],
        tools: p['maxTools'],
        childRequests: p['childRequests'],
        total: p['maxChildren'],
        parallel: p['maxChildren'],
        deadline: deadline,
        keepTools: 0,
      ),
    );
    try {
      if (book.cache == 'fixed' || book.cache == 'abc') {
        await fixedReplay();
        return;
      }
      final team = Delegation(
        leader: h,
        ledger: ledger,
        allowed: task['delegate'],
        driver: (session, role) => (script: driver(session), model: null),
        allowRetry: false,
        protectPrivateReads: true,
        onDenied: book.halt,
      );
      final result = await h.start();
      final first = now() - start;
      freeze();
      if (result['kind'] == 'stopped') book.halt(result['reason'] ?? 'stopped');
      if (active.isNotEmpty) book.halt('unresolved');
      await team.drained;
      if (result['kind'] == 'replace' &&
          (!edit ||
              result['text'] == text ||
              result['preview'] != '$before${result['text']}$after')) {
        book.halt('replacement');
      }
      if (left(deadline) <= 0) book.halt('deadline');
      final events = ledger.events;
      book.outcomes.add({
        'case': task['case'],
        'model': writer.id,
        'kind': result['kind'],
        'text': result['text'],
        'refs': ?result['refs'],
        'uses': ?result['uses'],
        'reason': ?result['reason'],
        'firstResultMs': first,
        'totalMs': now() - start,
        if (book.pair)
          'readers': [
            for (final j in ledger.jobs)
              {
                'run': j['run'],
                'session': j['session'],
                'mode': j['spec']['mode'],
                'state': j['state'],
                'revoked': j['revoked'],
                'report': events
                    .where((e) => e['kind'] == 'report' && e['run'] == j['run'])
                    .firstOrNull?['data']['report'],
              },
          ],
        'children': ledger.jobs.map((j) => j['session']).toSet().length,
        'tools': [
          for (final e in events)
            if (e['kind'] == 'tool') e['data']['name'],
        ],
        'reports': [
          for (final e in events)
            if (e['kind'] == 'report') e['data']['report'],
        ],
        'consumed': [
          for (final e in events)
            if (e['kind'] == 'consumed') e['run'],
        ],
        'observations': [
          for (final e in h.trace)
            if (e['kind'] == 'observed') e['observation'],
        ],
      });
      book.save();
    } finally {
      freeze();
      ledger.close();
    }
  }
}
