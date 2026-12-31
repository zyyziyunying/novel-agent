// One-shot H7 autonomous batch. The frozen offline library has no transport.
// The private host is reproduced verbatim below and checked before claim.
import 'dart:io';
import 'dart:typed_data';
import 'dart:math';
import 'h7_free.dart' as offline;
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:novel_agent/novel_agent.dart';
import 'package:novel_agent/src/harness/bounded_context.dart';
import 'package:novel_agent/src/harness/context_wire.dart';
import 'package:novel_agent/src/harness/harness.dart';
import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_agent/src/harness/materials.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_agent/src/harness/run_record.dart';
import 'package:novel_agent/src/openai_decision.dart';
import 'package:novel_agent/src/openai_responses.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';

import 'h7_bounded.dart' as bounded;
import 'h7_retrieval_fixture.dart';

const _batch = 'openai-h7-free-01';
const _model = OpenAiWriter.sol;
const _input = 8192,
    _output = 2048,
    _units = 16384,
    _reserve = 40960,
    _ceiling = 860160;
const _excerpt = '林舟在渡口等信。';
const _scene = '申时，林舟对阿岚说：“我认得陈默的笔迹。”酉时，画师陈默留下了同名的画签。戌时，船夫才对林舟说：“寄信人叫陈默。”';
const _goal = '核对选段中林舟转述时能否认出寄信人的笔迹，说明证据先后并给出处理建议。作者已更正旧稿：信始终没有拆开。只讨论，不改稿。';
const _reader = '读到这里，你先注意到什么？哪些原句让你这样想？';
const _guardText =
    '历史查询只定位，不产生引用。最近一次查询的 scanned 是本轮目录，read 须原样填其中的 chapter、version、start、end。引用只用回读所得的 ref。';
const _private = ['私下密约', '禁字', '密约已定', '私信暗号藏在红烛下'];
const _ids = ['T1', 'T2', 'T3', 'T4'];

String _hash(Json body) =>
    sha256.convert(utf8.encode(jsonEncode(body))).toString();
String _file(String path) =>
    sha256.convert(File(path).readAsBytesSync()).toString();
Json _copy(Json data) => jsonDecode(jsonEncode(data));
void _require(bool ok, String reason) {
  if (!ok) throw Denied(reason);
}

bool _safe(Object? value) => !_private.any(jsonEncode(value).contains);
String _partition(String id, String run) => 'novel-h7-free-01-$id-$run';
int _leader(String id) => id == 'T4' ? 5 : 4;
int _tools(String id) => id == 'T4' ? 8 : 3;
int _seconds(String id) => id == 'T4' ? 600 : 270;

const _path = '.local/$_batch';
const _source = 'agent/tool/h7_free_live.dart';
const manifest =
    'c313392c602778e9f61ee1d51f7635929e76fb98a35e9bf0f9c5c4f7bb99addf';
const _endpoint = 'https://api.openai.com/v1/responses';
final Json _plan = offline.frozenPlan();
Json _task(String id) => _plan['tasks'][_ids.indexOf(id)];

void _verify() {
  _require(
    digest(_plan) == manifest &&
        digest(offline.frozenPlan()) == manifest &&
        (_plan['sources'] as Json).entries.every(
          (e) => _file(e.key) == e.value,
        ),
    'manifest',
  );
}

Future<void> _audit() async {
  _verify();
  _require(
    digest(await offline.freePlan()) == manifest &&
        _model.reserve(_input, _output) == _reserve,
    'manifest',
  );
  final host = File(
    'agent/tool/h7_free_host.dart',
  ).readAsLinesSync().skip(2).join('\n');
  _require(File(_source).readAsStringSync().trimRight().endsWith(host), 'host');
}

void validateApproval(Json approval, DateTime now) {
  final time = DateTime.parse(approval['checkedUtc']);
  final expected = {
    'batch': _batch,
    'approve': manifest,
    'checkedUtc': approval['checkedUtc'],
    'runnerSha256': _file(_source),
    'counts': 21,
    'generations': 21,
    'maxMicroUsd': _ceiling,
    'verified': [
      'model',
      'rates',
      'freeCount',
      'noExtras',
      'balance',
      'monthlyLimit',
    ],
  };
  _require(
    time.isUtc &&
        !time.isAfter(now) &&
        now.difference(time) < const Duration(minutes: 10) &&
        digest(expected) == digest(approval),
    'approval',
  );
}

final class _Journal {
  _Journal(this.path, this.mock);
  final String path;
  final bool mock;
  bool realClock = true;
  final rows = <Json>[];
  final watch = Stopwatch();
  late final Json state = {
    'batch': _batch,
    'manifest': manifest,
    'runnerSha256': _file(_source),
    'mock': mock,
    'complete': false,
    'spent': 0,
    'held': 0,
    'attempts': rows,
  };
  void claim() {
    _require(!File('$path.json').existsSync(), 'claimed');
    File('$path.lock').createSync(exclusive: true);
    state['startedUtc'] = DateTime.now().toUtc().toIso8601String();
    watch.start();
    save();
  }

  void save() {
    state['elapsedMs'] = watch.elapsedMilliseconds;
    final tmp = File('$path.tmp');
    tmp.createSync(exclusive: true);
    tmp.writeAsStringSync(
      jsonEncode({'hash': digest(state), 'data': state}),
      flush: true,
    );
    tmp.renameSync('$path.json');
  }

  Json read() {
    final doc = jsonDecode(File('$path.json').readAsStringSync());
    final Json data = doc['data'];
    _require(
      digest(data) == doc['hash'] &&
          data['manifest'] == manifest &&
          data['mock'] == mock,
      'journal',
    );
    return data;
  }
}

typedef Fixture =
    Future<Json> Function(
      bool count,
      Json body,
      int ordinal,
      String run,
      Json view,
    );

final class _Transport {
  _Transport(this.key, this.fixture);
  final String key;
  final Fixture? fixture;
  HttpClient? client;
  int? port;
  void close() {
    client?.close(force: true);
    client = null;
    port = null;
  }

  Future<Json> send(
    List<int> bytes,
    bool count,
    int ordinal,
    String run,
    Json view,
    Json row,
    void Function() guard,
  ) async {
    if (fixture != null) {
      return fixture!(
        count,
        jsonDecode(utf8.decode(bytes)),
        ordinal,
        run,
        _copy(view),
      );
    }
    final uri = Uri.parse(count ? '$_endpoint/input_tokens' : _endpoint);
    final c = client ??= (HttpClient()
      ..autoUncompress = false
      ..findProxy = ((_) => 'DIRECT')
      ..maxConnectionsPerHost = 1
      ..idleTimeout = const Duration(seconds: 15));
    final tick = Stopwatch()..start();
    guard();
    final req = await c.postUrl(uri);
    guard();
    final p = req.connectionInfo?.localPort;
    row['link'] = p == null
        ? 'unknown'
        : port == null
        ? 'first'
        : p == port
        ? 'same'
        : 'changed';
    port = p;
    row['connectMs'] = tick.elapsedMilliseconds;
    req.followRedirects = false;
    req.persistentConnection = true;
    req.headers.contentType = ContentType.json;
    req.headers.set('accept-encoding', 'identity');
    req.headers.set('authorization', 'Bearer $key');
    req.contentLength = bytes.length;
    _verify();
    guard();
    req.add(bytes);
    final res = await req.close();
    row['http'] = res.statusCode;
    row['persistent'] = res.persistentConnection;
    _require(res.statusCode == 200, 'http');
    final buf = BytesBuilder(copy: false);
    await for (final chunk in res) {
      _require(buf.length + chunk.length <= 1048576, 'size');
      buf.add(chunk);
    }
    if (!res.persistentConnection) close();
    return jsonDecode(utf8.decode(buf.takeBytes()));
  }
}

final class _Book {
  _Book(this.journal, this.fixture, this.key);
  final _Journal journal;
  final Fixture? fixture;
  final String key;
  final Map<String, _Transport> clients = {};
  final active = <String>{};
  final start = 0;
  // H2 must see one coherent snapshot during a synchronous projection.
  // Refresh at the dispatch boundaries, including before any HTTP send.
  int time() => last;
  int get elapsed => journal.realClock ? journal.watch.elapsedMilliseconds : 0;
  int wall = DateTime.now().millisecondsSinceEpoch;
  final frozen = _plan;
  final pairs = <Json>[], outcomes = <Json>[];
  final seen = <String>{};
  final historyActions = <String>{};
  final runs = <String, int>{};
  final tools = <String, int>{};
  int rootStart = 0, counts = 0, generations = 0, spent = 0, held = 0, last = 0;
  String? stopped;
  void fail(Object e) {
    stopped ??= e is HandshakeException
        ? 'handshake'
        : e is SocketException
        ? 'network'
        : e is Denied
        ? e.reason
        : e is TimeoutException
        ? 'timeout'
        : 'invalid';
  }

  int left(String id) {
    final instant = DateTime.now().millisecondsSinceEpoch;
    _require(instant >= wall, 'clock');
    wall = instant;
    final now = elapsed;
    _require(stopped == null, stopped ?? 'closed');
    _require(now >= start && now >= last, 'clock');
    last = now;
    final ms =
        [
          start + 1500000,
          rootStart + _seconds(id) * 1000,
        ].reduce((a, b) => a < b ? a : b) -
        now;
    _require(ms > 0, 'deadline');
    return ms;
  }

  Json remaining(String id, String run) {
    final leader = run == 'lead';
    final ms = left(id);
    return {
      'tools': leader
          ? _tools(id) - (tools[id] ?? 0)
          : 1 - (runs['$id/$run'] ?? 0),
      'decisions': (leader ? _leader(id) : 2) - (runs['$id/$run'] ?? 0),
      'readUnitsPerQuery': 4096,
      // The first frame shows the root allowance. The host checks the
      // actual remaining time before every count and generation.
      'time': runs.containsKey('$id/$run') ? ms : _seconds(id) * 1000,
    };
  }

  void save() {
    journal.state.addAll({
      'spent': spent,
      'held': held,
      'counts': counts,
      'generations': generations,
      'tools': tools,
      'pairs': pairs,
      'outcomes': outcomes,
      'stopped': stopped,
    });
    journal.save();
  }

  Future<Json> send(
    bool counting,
    Json body,
    Json pair,
    int ordinal,
    Json view,
  ) async {
    final String id = pair['id'], run = pair['run'];
    final startMs = journal.watch.elapsedMilliseconds;
    final deadline = startMs + min<int>(left(id), counting ? 15000 : 45000);
    final bytes = utf8.encode(jsonEncode(body));
    final hash = sha256.convert(bytes).toString();
    _require(
      hash == pair[counting ? 'countSha256' : 'generationSha256'],
      'wire',
    );
    final row = <String, dynamic>{
      'id': id,
      'run': run,
      'step': pair['step'],
      'ordinal': ordinal,
      'startMs': startMs,
      'kind': counting ? 'count' : 'generate',
      'sha256': hash,
      'state': 'pending',
    };
    final client = clients.putIfAbsent(
      pair['partition'],
      () => _Transport(key, fixture),
    );
    void guard() {
      _require(_file(_source) == journal.state['runnerSha256'], 'runner');
      _verify();
      left(id);
      _require(
        row['state'] == 'pending' &&
            journal.watch.elapsedMilliseconds < deadline,
        'timeout',
      );
    }

    journal.rows.add(row);
    save();
    try {
      guard();
      final raw = await client
          .send(bytes, counting, ordinal, run, view, row, guard)
          .timeout(
            Duration(
              milliseconds: max(
                1,
                deadline - journal.watch.elapsedMilliseconds,
              ),
            ),
          );
      _require(journal.watch.elapsedMilliseconds < deadline, 'timeout');
      row['state'] = 'received';
      return raw;
    } catch (e) {
      row['state'] = 'stopped';
      fail(e);
      client.close();
      rethrow;
    } finally {
      row['ms'] = journal.watch.elapsedMilliseconds - startMs;
    }
  }

  Future<Json> decide(String id, String run, Json view) async {
    final session = '$id/$run';
    _require(active.add(session), 'concurrentRun');
    Json? row;
    try {
      final child = run != 'lead';
      final partition = _partition(id, run);
      final scope = _task(id);
      final key = '$id/$run';
      final n = runs[key] ?? 0;
      _require(_safe(view) && scope['partitions'].contains(partition), 'scope');
      _require(
        n < (child ? 2 : _leader(id)) &&
            counts < 21 &&
            spent + held + _reserve <= _ceiling,
        'budget',
      );
      _require(
        view['canEdit'] == false &&
            view['selection']['text'] == scope['selection'] &&
            view['goal'] == (child ? _reader : scope['goal']) &&
            view.containsKey('collaboration') == (id == 'T4' && !child) &&
            digest([for (final tool in view['tools']) tool['name']]) ==
                digest(scope['tools']),
        'scope',
      );
      final wire = ContextWire.build(view, Breakpoints.spaced, child: child);
      wire.verify(view, Breakpoints.spaced, child: child);
      final count = _copy(wire.count);
      if (id == 'T4') {
        // Use the L1 pair instructions and schema together. The general
        // delegation prompt describes scoped reads which T4 does not allow.
        count['input'][0]['content'] =
            pairPrompt + (child ? pairReaderPrompt : pairTeamPrompt);
        count['text']['format']['schema'] = actionSchema(
          view,
          child: child,
          pair: true,
        );
      }
      final generation = <String, dynamic>{
        ...generationBody(count, _output),
        'prompt_cache_options': {'mode': 'explicit'},
        'prompt_cache_key': partition,
      };
      final units = jsonEncode(generation).length;
      _require(_safe(generation), 'visibility');
      _require(
        units <= _units && jsonEncode(count).length <= _units,
        'localLimit',
      );
      final initial = {
        'countSha256': _hash(count),
        'generationSha256': _hash(generation),
        'units': units,
        'marks': wire.marks,
      };

      if (!child && n == 0) {
        _require(
          digest(initial) ==
              digest(frozen['tasks'][_ids.indexOf(id)]['initial']),
          'initial',
        );
      }
      _verify();
      left(id);
      row = <String, dynamic>{
        'id': id,
        'run': run,
        'step': n + 1,
        'partition': partition,
        ...initial,
        'state': 'counting',
        'countBody': count,
      };
      runs[key] = n + 1;
      pairs.add(row);
      final ordinal = ++counts;
      final c = await send(true, count, row, ordinal, view);
      _verify();
      left(id);
      final input = c['input_tokens'];
      _require(
        c['object'] == 'response.input_tokens' &&
            c['error'] == null &&
            input is int &&
            input > 0 &&
            input <= _input,
        'count',
      );
      _require(
        spent + held + _reserve <= _ceiling && generations < 21,
        'budget',
      );
      row['inputTokens'] = input;
      row['state'] = 'reserved';
      held += _reserve;
      generations++;

      final raw = await send(false, generation, row, ordinal, view);
      // A concurrent sibling may have stopped the batch. Settle trusted
      // usage for this in-flight response, but never deliver a late action.
      final response = raw['id'];
      _require(
        raw['object'] == 'response' &&
            raw['model'] == _model.id &&
            raw['service_tier'] == 'default' &&
            response is String &&
            RegExp(r'^resp_[A-Za-z0-9_-]{1,160}$').hasMatch(response) &&
            seen.add(response),
        'identity',
      );
      final usage = _model.meter(raw['usage'], input, _output);
      final fee = usage['microUsd'] as int;
      _require(fee <= _reserve, 'budget');
      held -= _reserve;
      spent += fee;
      row['usage'] = usage;
      row['state'] = 'metered';
      row['completion'] = completionMetadata(raw);
      save();
      _verify();
      left(id);
      final opt = raw['prompt_cache_options'];
      _require(
        opt is Json &&
            opt['mode'] == 'explicit' &&
            opt['ttl'] == '30m' &&
            opt['comparison_response_id'] == null &&
            (!opt.containsKey('prewarm') || opt['prewarm'] == false),
        'cacheMode',
      );
      final ttl =
          raw['usage']['input_tokens_details']['cache_write_tokens_details'];
      _require(
        usage['writes'] != null &&
            (ttl == null ||
                ttl is Json &&
                    ttl['ttl_30m_tokens'] is int &&
                    ttl['ttl_30m_tokens'] == usage['writes'] &&
                    ttl['ttl_12h_tokens'] is int &&
                    ttl['ttl_12h_tokens'] == 0),
        'cacheWrites',
      );
      row['cache'] = 'explicit-30m';
      row['ttlDetail'] = ttl == null ? 'absent' : 'matched';
      final d = parseDecisionResponse(raw, view, child: child);
      _require(usage['output'] > usage['reasoning'] && _safe(d), 'visibility');
      if (d['kind'] == 'delegate') {
        _require(
          ['spawn', 'wait', 'cancel'].contains(d['name']) &&
              (d['name'] != 'spawn' ||
                  d['args']['mode'] == 'fresh' &&
                      d['args']['refs'].isEmpty &&
                      d['args']['until'] == view['until'] &&
                      d['args']['deliverable'] == 'observation' &&
                      !d['args'].containsKey('preset')),
          'readerScope',
        );
      }
      if (d['kind'] == 'tool' || d['kind'] == 'delegate') {
        _require(
          (tools[id] ?? 0) < _tools(id) && n + 1 < (child ? 2 : _leader(id)),
          'toolLimit',
        );
        if (id != 'T4') {
          _require(historyActions.add(digest([id, d])), 'noProgress');
        }
        tools[id] = (tools[id] ?? 0) + 1;
      }
      _require(!jsonEncode(d).contains(this.key), 'output');
      row['decision'] = d;
      row['proposal'] = d['name'] ?? d['kind'];
      row['state'] = 'ok';
      return d;
    } catch (e) {
      fail(e);
      if (row != null) row['error'] = stopped;
      rethrow;
    } finally {
      active.remove(session);
      save();
    }
  }
}

Future<Json> _run(_Journal journal, String key, Fixture? fixture) async {
  final b = _Book(journal, fixture, key);
  final times = <String, int>{};
  journal.state['taskMs'] = times;
  journal.claim();
  try {
    for (final id in _ids) {
      final begin = journal.watch.elapsedMilliseconds;
      b.rootStart = b.elapsed;
      try {
        b.left(id);
        final result = id == 'T4'
            ? await _timeline(b)
            : await _history(b, id, true);
        b.left(id);
        b.outcomes.add({'id': id, ...result});
      } finally {
        times[id] = journal.watch.elapsedMilliseconds - begin;
        b.save();
      }
    }
    _require(
      b.held == 0 && b.active.isEmpty && b.outcomes.length == 4,
      'unsettled',
    );
    journal.state['complete'] = true;
  } catch (e) {
    b.fail(e);
  } finally {
    for (final c in b.clients.values) {
      c.close();
    }
    b.save();
  }
  return journal.read();
}

Future<Json> simulate(
  Directory dir,
  Fixture reply, {
  bool realClock = false,
}) async {
  await _audit();
  return _run(
    _Journal('${dir.path}/mock', true)..realClock = realClock,
    'fixture-only',
    reply,
  );
}

Json _review(Json data) => {
  'complete': data['complete'],
  'answers': [
    for (final item in data['outcomes'] ?? [])
      {
        'task': item['id'],
        'question': _task(item['id'])['goal'],
        'selection': _task(item['id'])['selection'],
        'scope': _task(item['id'])['scope'],
        'text': item['text'],
      },
  ],
};

Future<void> main(List<String> args) async {
  try {
    _require(args.length == 1, 'command');
    final book = _Journal(_path, false);
    if (args.single == 'review' || args.single == 'inspect') {
      final saved = book.read();
      stdout.writeln(
        jsonEncode(args.single == 'inspect' ? saved : _review(saved)),
      );
      return;
    }
    _require(
      args.single == 'execute' &&
          Platform.script.toFilePath() ==
              '${Directory.current.resolveSymbolicLinksSync()}/$_source' &&
          Directory('.local').resolveSymbolicLinksSync() ==
              '${Directory.current.resolveSymbolicLinksSync()}/.local',
      'scope',
    );
    final Json approval = jsonDecode(stdin.readLineSync() ?? '');
    validateApproval(approval, DateTime.now().toUtc());
    await _audit();
    final key = Platform.environment['OPENAI_API_KEY'] ?? '';
    _require(
      RegExp(r'^sk-proj-[A-Za-z0-9_-]{40,504}$').hasMatch(key),
      'credential',
    );
    validateApproval(approval, DateTime.now().toUtc());
    book.state['checkedUtc'] = approval['checkedUtc'];
    final result = await _run(book, key, null);
    stdout.writeln(jsonEncode(_review(result)));
    if (!result['complete']) exitCode = 1;
  } catch (_) {
    stderr.writeln(
      'H7 autonomous-01 stopped. Inspect the claim and ledger. Do not retry.',
    );
    exitCode = 1;
  }
}

// Keep authority, location indices and live re-read closures outside the view.
// A locator alone cannot satisfy a citation, including for a character fact.
Future<Json> _history(_Book bookState, String id, bool noise) async {
  late Database sql;
  final db = AuthorSite.create().open(onOpen: (d) => sql = d);
  final pages = <HistoryPage>[];
  try {
    buildFerry(sql, noise: noise);
    if (id == 'T3') await remember(db, noise: noise);
    final task = _task(id);
    final scope = task['scope'];
    final memory = id == 'T3';
    final lookup = memory ? Tool.knowledge : Tool.search;
    final request = AuthorRequest.fromJson({
      ...historyRequest(
        db,
        id: id,
        observer: scope['observer'],
        rights: [memory ? 'memory' : 'read'],
        text: task['goal'],
      ).data,
      'end': _excerpt.length,
    });
    final grant = historical(
      first: scope['first'],
      kind: memory ? HistoryKind.memory : HistoryKind.prose,
      aliases: {},
    );
    final binding = bounded.binding(run: id, revision: digest([id, scope]));
    final fixed = <String, dynamic>{
      'goal': task['goal'],
      'canEdit': false,
      'policy': _guardText,
      'target': 1,
      'permission': 1,
      'selection': Selection(
        book,
        'c101',
        'v101',
        db.body(book, 'c101', 'v101'),
        0,
        request.data['end'],
      ).visible,
      'scope': scope,
      'until': 100,
      'observer': ?scope['observer'],
      'tools': [lookup.description, Tool.read.description],
    };
    final window = BoundedContext();
    final events = <ContextEvent>[];
    final pins = <String, Json Function()>{};
    final lookups = <Json>[];
    HistoryPage? current;
    bool verify(String ref, Json hit) =>
        pins.containsKey(ref) && digest(pins[ref]!()) == digest(hit);
    while (true) {
      final frame = ContextFrame(
        binding: binding,
        task: fixed,
        events: events,
        remaining: bookState.remaining(id, 'lead'),
        budget: bounded.budget(_units),
        requiredRefs: pins.keys.toSet(),
      );
      final decision = await window.decide(
        read: (_) => frame,
        verify: verify,
        permits: _safe,
        script: (view) => bookState.decide(id, 'lead', view),
      );
      if (decision['kind'] != 'tool') {
        return {
          ...decision,
          'lookups': lookups,
          'read': [for (final get in pins.values) get()],
        };
      }
      final Json args = decision['args'];
      late Json observation;
      if (decision['name'] == lookup.name) {
        final page = db.locateHistory(
          request,
          HistoryQuery(args['query']),
          scope: grant,
        );
        pages.add(page);
        current = page;
        _require(page.status != HistoryStatus.denied, 'denied');
        // Location metadata only. No hidden source or body digest in the page.
        final status = page.status.name;
        lookups.add({
          'status': status,
          'count': page.locations.length,
          'more': page.more,
        });
        observation = {
          'scanned': [
            for (final location in page.locations) {...location, 'returned': 0},
          ],
          'matches': [],
          'truncated': page.more,
          'gap': '$status。仅定位，未回读。未匹配不等于不存在。',
        };
      } else {
        _require(decision['name'] == 'read' && current != null, 'scope');
        final page = current!;
        final index = page.locations.indexWhere(
          (p) => digest(Map.of(p)..remove('source')) == digest(args),
        );
        _require(index >= 0, 'foreignLocation');
        final selected = page.select([index]);
        final ref = 'e${pins.length + 1}';
        Json get() => {...selected.read().single, 'ref': ref};
        final hit = get();
        _require(
          hit['source'] == (memory ? 'fact' : 'prose') && _safe(hit),
          'visibility',
        );
        pins[ref] = get;
        final String quote = hit['quote'];
        observation = {
          'scanned': [
            {
              ...page.locations[index],
              'units': quote.length,
              'returned': quote.length,
              'digest': digest(quote),
            },
          ],
          'matches': [hit],
          'truncated': false,
        };
      }
      events.add(
        ContextEvent(binding, events.length + 1, {
          'decision': decision,
          'observation': observation,
        }),
      );
    }
  } finally {
    for (final p in pages) {
      p.close();
    }
    db.close();
  }
}

// H2 owns report isolation, delivery and consumption. The author correction
// belongs to the leader only. Readers get the selected timeline verbatim.
Future<Json> _timeline(_Book b) async {
  const id = 'T4';
  final selection = Selection(book, 'c101', 'v101', _scene, 0, _scene.length);
  late RunRecords records;
  var children = 0, refs = 0;
  final reports = <String, Json>{};
  final windows = <String, BoundedContext>{};
  Json? delivery;
  Future<Json> run(String session, String alias, Json raw) async {
    final child = alias != 'lead';
    try {
      return await records.decide(
        session,
        raw,
        (input) async {
          final view = _copy(input);
          view['remaining'] = b.remaining(id, alias);
          if (child) {
            _require(
              view['selection']['version'] == 'visible' &&
                  view['goal'] == _reader &&
                  !view.containsKey('collaboration') &&
                  !jsonEncode(view).contains('没有拆开'),
              'readerScope',
            );
          } else {
            view['collaboration'] = {
              'kind': 'delegate',
              'modes': ['fresh'],
              'operations': ['spawn', 'wait', 'cancel'],
              'deliverables': ['observation'],
            };
            for (final e in view['history']) {
              final o = e['observation'];
              if (o?['report'] case final Json report) {
                reports[o['run']] = report;
              }
            }
          }
          final result = await b.decide(id, alias, view);
          if (!child && !['delegate', 'tool'].contains(result['kind'])) {
            if (result['kind'] == 'answer') {
              final used = {for (final item in result['uses']) item['run']};
              _require(
                used.length == reports.length && used.containsAll(reports.keys),
                'reportUse',
              );
            }
            delivery = _copy(result);
          }
          return result;
        },
        view: ReplayView.aliases,
        bounded: (
          window: windows.putIfAbsent(alias, () => BoundedContext()),
          budget: () => bounded.budget(_units),
          requiredRefs: <String>{},
          verify: (ref, pin) =>
              pin['text'] == _scene &&
              pin['version'] == (child ? 'visible' : 'v101'),
        ),
      );
    } catch (e) {
      b.fail(e);
      rethrow;
    }
  }

  final h = Harness(
    id: 'lead',
    goal: _goal,
    workspace: 'h7-free',
    revision: 1,
    target: 1,
    permission: 1,
    selection: selection,
    room: ReadingRoom(book, 100, []),
    canEdit: false,
    allowed: [Tool.selection],
    maxSteps: 5,
    maxTools: 8,
    permits: _safe,
    now: () => b.time() - b.rootStart,
    deadline: 600000,
    newReference: () => 'p${++refs}',
    decide: (raw) => run('lead', 'lead', raw),
  );
  final ledger = RunLedger.create(
    scope: Delegation.scopeOf(h),
    now: h.now,
    limits: const Limits(
      requests: 9,
      tools: 8,
      parallel: 2,
      total: 2,
      childRequests: 2,
      childTools: 1,
      deadline: 600000,
      keepTools: 0,
    ),
  );
  try {
    final team = Delegation(
      leader: h,
      ledger: ledger,
      allowRetry: false,
      protectPrivateReads: true,
      transferable: [Tool.selection],
      onDenied: (reason) => b.fail(Denied(reason)),
      driver: (session, role) {
        final alias = 'r${++children}';
        return (model: null, script: (Json raw) => run(session, alias, raw));
      },
    );
    records = RunRecords(team);
    final result = await h.start();
    await team.drained;
    _require(
      b.stopped == null && result['kind'] != 'stopped' && delivery != null,
      b.stopped ?? result['reason'] ?? 'delivery',
    );
    return {...delivery!, 'reports': reports, 'readers': children};
  } finally {
    ledger.close();
  }
}
