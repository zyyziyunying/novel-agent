// One approved H7 comparison. Independent of the frozen offline CLI and L1.
// No caller-supplied hosts, prompts, partitions, prices or resume offsets.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:novel_agent/src/harness/context_wire.dart';
import 'package:novel_agent/src/harness/ledger.dart' show Denied;
import 'package:novel_agent/src/harness/materials.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_agent/src/openai_decision.dart';
import 'package:novel_agent/src/openai_responses.dart';
import 'package:novel_contracts/novel_contracts.dart';

import 'h7_baseline.dart' as base;
import 'h7_fixed.dart' as fixed;

const manifest =
    'c9b2fe281002d016a489d9ae2bc9713fb4682b2e78addd5b2ef29d7ef1a0d485';
const batch = 'openai-h7-fixed-01';
const _model = OpenAiWriter.sol;
const _reserve = 61440, _max = 737280;
const _endpoint = 'https://api.openai.com/v1/responses';
const _file = '.local/$batch';
const _source = 'agent/tool/h7_fixed_live.dart';

void _guard(bool ok, String reason) {
  if (!ok) throw Denied(reason);
}

String _sha(List<int> bytes) => sha256.convert(bytes).toString();
String _hash(Json body) => _sha(utf8.encode(jsonEncode(body)));
void _verify() {
  _guard(digest(fixed.frozenPlan()) == manifest, 'manifest');
}

void validateApproval(Json approval, DateTime now) {
  final time = DateTime.parse(approval['checkedUtc']);
  final expected = {
    'batch': batch,
    'approve': manifest,
    'checkedUtc': approval['checkedUtc'],
    'runnerSha256': _sha(File(_source).readAsBytesSync()),
    'counts': 12,
    'generations': 12,
    'maxMicroUsd': _max,
    'verified': [
      'model',
      'rates',
      'freeCount',
      'noExtras',
      'balance',
      'monthlyLimit',
    ],
  };
  _guard(
    time.isUtc &&
        !time.isAfter(now) &&
        now.difference(time) < const Duration(minutes: 10) &&
        digest(expected) == digest(approval),
    'approval',
  );
}

// Use pinned ranges only after independently recomputing the entire H7 plan.
// The original fixture is private. Reconstruct its six eligible observations,
// then require byte equality with BOTH seals before admitting any request.
typedef _Pair = ({
  String arm,
  int frame,
  Json view,
  Json count,
  Json generation,
  Json seal,
});

Future<List<_Pair>> _pairs() async {
  _verify();
  final plan = await fixed.fixedPlan();
  _guard(
    digest(plan) == manifest && _model.reserve(16384, 2048) == _reserve,
    'manifest',
  );
  final probes =
      jsonDecode(
            File(
              'docs/research/runs/2026-12-31-h75/cases.json',
            ).readAsStringSync(),
          )['probes']
          as List;
  final text = ('潮' * 300 + probes.map((p) => p['line']).join()).padRight(
    2000,
    '雨',
  );
  final events = <Json>[];
  for (var i = 1; i <= 6; i++) {
    final n = i == 1 ? 2 : 99;
    final room = ReadingRoom(base.work, 100, [
      Passage(
        work: base.work,
        chapter: n,
        version: 'v$n',
        start: i == 1 ? 192 : 0,
        end: i == 1 ? 639 : 2000,
        load: () => i == 1 ? text.substring(192, 639) : base.chapter(99, 100),
      ),
    ]);
    final args = {'query': i == 1 ? '陈默' : base.marker(i)};
    events.add({
      'decision': {'kind': 'tool', 'name': 'search', 'args': args},
      'observation': room.query(Tool.search, args, () => 'e$i', (_) {}),
    });
  }
  _guard(
    digest(events.first['observation']['matches'].single) ==
        plan['fixture']['pinSha256'],
    'pin',
  );
  final pairs = <_Pair>[];
  for (final Json arm in plan['arms']) {
    for (final Json seal in arm['frames']) {
      final int i = seal['frame'];
      final history = events.take(i).toList();
      for (final List range in seal['ranges']) {
        _guard(range.first == 2 && range.last == 3 && i >= 5, 'range');
        history.replaceRange(1, 3, [
          {
            'navigationOnly': {
              'rule': plan['rule'],
              'first': 2,
              'last': 3,
              'tool': 'search',
              'scanned': events[1]['observation']['scanned'],
              'truncated': false,
            },
          },
        ]);
      }
      final view = <String, dynamic>{
        'goal': '核实获准材料中的「陈默」，无依据时说明缺口。',
        'target': 1,
        'permission': 1,
        'policy': 'h1-v1',
        'selection': Selection(
          base.work,
          'c100',
          'v100',
          base.chapter(100, 100),
          0,
          8,
        ).visible,
        'until': 100,
        'tools': [Tool.search.description],
        'history': history,
        'remaining': {
          'tools': 20 - i,
          'decisions': 21 - i,
          'readUnitsPerQuery': 4096,
          'time': 10000 - i,
        },
      };
      final wire = ContextWire.build(view, Breakpoints.spaced, child: false);
      wire.verify(view, Breakpoints.spaced, child: false);
      final gen = <String, dynamic>{
        ...wire.generation,
        'prompt_cache_key': arm['partition'],
      };
      _guard(
        _hash(wire.count) == seal['countSha256'] &&
            _hash(gen) == seal['generationSha256'] &&
            jsonEncode(gen).length <= 16384 &&
            jsonEncode(wire.count).length <= 16384,
        'wire',
      );
      pairs.add((
        arm: arm['id'] as String,
        frame: i,
        view: view,
        count: wire.count,
        generation: gen,
        seal: seal,
      ));
    }
  }
  _guard(pairs.length == 12, 'frames');
  return pairs;
}

final class _Journal {
  _Journal(this.path, this.mock);
  final String path;
  final bool mock;
  final rows = <Json>[];
  final watch = Stopwatch();
  late final Json state = {
    'batch': batch,
    'manifest': manifest,
    'runnerSha256': _sha(File(_source).readAsBytesSync()),
    'mock': mock,
    'complete': false,
    'spent': 0,
    'held': 0,
    'attempts': rows,
  };
  void claim() {
    _guard(!File('$path.json').existsSync(), 'claimed');
    File('$path.lock').createSync(exclusive: true);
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
    _guard(
      digest(data) == doc['hash'] &&
          data['manifest'] == manifest &&
          data['mock'] == mock,
      'journal',
    );
    return data;
  }
}

typedef Fixture = Future<Json> Function(bool count, Json body, int ordinal);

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
    _Journal book,
    Json row,
    void Function() guard,
  ) async {
    if (fixture != null) {
      return fixture!(count, jsonDecode(utf8.decode(bytes)), book.rows.length);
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
    guard();
    row['http'] = res.statusCode;
    row['persistent'] = res.persistentConnection;
    _guard(res.statusCode == 200, 'http');
    final buf = BytesBuilder(copy: false);
    await for (final chunk in res) {
      guard();
      _guard(buf.length + chunk.length <= 1048576, 'size');
      buf.add(chunk);
    }
    if (!res.persistentConnection) close();
    return jsonDecode(utf8.decode(buf.takeBytes()));
  }
}

void _accept(
  Json raw,
  Json row,
  _Pair pair,
  _Journal book,
  Set<String> ids,
  int counted,
  String key,
) {
  final id = raw['id'];
  _guard(
    raw['object'] == 'response' &&
        raw['model'] == _model.id &&
        raw['service_tier'] == 'default' &&
        id is String &&
        RegExp(r'^resp_[A-Za-z0-9_-]{1,160}$').hasMatch(id) &&
        ids.add(id),
    'identity',
  );
  final usage = _model.meter(raw['usage'], counted, 2048);
  _guard(usage['microUsd'] <= _reserve, 'reserve');
  row['usage'] = usage;
  book.state['spent'] += usage['microUsd'];
  book.state['held'] = 0;
  row['completion'] = completionMetadata(raw);
  final opt = raw['prompt_cache_options'];
  _guard(
    opt is Json &&
        opt['mode'] == 'explicit' &&
        opt['ttl'] == '30m' &&
        opt['comparison_response_id'] == null &&
        (!opt.containsKey('prewarm') || opt['prewarm'] == false),
    'cacheMode',
  );
  final ttl =
      raw['usage']['input_tokens_details']['cache_write_tokens_details'];
  _guard(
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
  final answer = parseDecisionResponse(raw, pair.view, child: false);
  _guard(
    usage['output'] > usage['reasoning'] && !jsonEncode(answer).contains(key),
    'output',
  );
  final allowed = <String>{
    for (final e in pair.view['history'])
      for (final hit in e['observation']?['matches'] ?? []) hit['ref'],
  };
  _guard(
    allowed.contains('e1') && allowed.containsAll(answer['refs'] ?? []),
    'citation',
  );
  row['proposal'] = answer['kind'];
  row['refs'] = answer['refs'] ?? [];
}

Future<Json> _run(
  List<_Pair> pairs,
  _Journal book,
  _Transport transport,
) async {
  final ids = <String>{};
  var phase = 'start';
  var began = 0;
  book.claim();
  try {
    for (final pair in pairs) {
      if (pair.frame == 1) transport.close();
      int? counted;
      for (final count in [true, false]) {
        _verify();
        final bytes = utf8.encode(
          jsonEncode(count ? pair.count : pair.generation),
        );
        final hash = _sha(bytes);
        _guard(
          hash == pair.seal[count ? 'countSha256' : 'generationSha256'],
          'wire',
        );
        _guard(
          book.rows.length < 24 &&
              book.state['held'] == 0 &&
              book.state['spent'] + _reserve <= _max,
          'budget',
        );
        final start = began = book.watch.elapsedMilliseconds;
        final deadline = min(780000, start + (count ? 15000 : 45000));
        void guard() {
          _guard(
            phase == 'running' && book.watch.elapsedMilliseconds < deadline,
            'timeout',
          );
        }

        phase = 'running';
        guard();
        final row = <String, dynamic>{
          'arm': pair.arm,
          'frame': pair.frame,
          'kind': count ? 'count' : 'generate',
          'sha256': hash,
          'state': 'pending',
        };
        if (!count) book.state['held'] = _reserve;
        book.rows.add(row);
        book.save();
        guard();
        final raw = await transport
            .send(bytes, count, book, row, guard)
            .timeout(
              Duration(
                milliseconds: max(1, deadline - book.watch.elapsedMilliseconds),
              ),
            );
        guard();
        if (count) {
          final n = raw['input_tokens'];
          _guard(
            raw['object'] == 'response.input_tokens' &&
                raw['error'] == null &&
                n is int &&
                n > 0 &&
                n <= 16384,
            'count',
          );
          row['inputTokens'] = counted = n;
        } else {
          _accept(raw, row, pair, book, ids, counted!, transport.key);
        }
        _verify();
        guard();
        row['state'] = 'ok';
        row['ms'] = book.watch.elapsedMilliseconds - start;
        phase = 'settled';
        book.save();
      }
    }
    book.state['complete'] = true;
  } on Object catch (e) {
    book.state['stopped'] = e is Denied
        ? e.reason
        : e is TimeoutException
        ? 'timeout'
        : e is HandshakeException
        ? 'handshake'
        : e is SocketException
        ? 'socket'
        : 'invalid';
    if (book.rows.isNotEmpty && book.rows.last['state'] == 'pending') {
      book.rows.last['state'] = 'stopped';
      book.rows.last['ms'] = book.watch.elapsedMilliseconds - began;
    }
  } finally {
    phase = 'closed';
    transport.close();
    book.save();
  }
  return book.read();
}

Future<Json> simulate(Directory dir, Fixture reply) async => _run(
  await _pairs(),
  _Journal('${dir.path}/mock', true),
  _Transport('fixture-only', reply),
);

Future<void> main(List<String> args) async {
  try {
    _guard(args.length == 1, 'command');
    if (args.single == 'inspect') {
      stdout.writeln(jsonEncode(_Journal(_file, false).read()));
      return;
    }
    _guard(
      args.single == 'execute' &&
          Platform.script.toFilePath() ==
              '${Directory.current.resolveSymbolicLinksSync()}/$_source' &&
          Directory('.local').resolveSymbolicLinksSync() ==
              '${Directory.current.resolveSymbolicLinksSync()}/.local',
      'scope',
    );
    final Json approval = jsonDecode(stdin.readLineSync() ?? '');
    validateApproval(approval, DateTime.now().toUtc());
    final pairs = await _pairs();
    final key = Platform.environment['OPENAI_API_KEY'] ?? '';
    _guard(
      RegExp(r'^sk-proj-[A-Za-z0-9_-]{40,504}$').hasMatch(key),
      'credential',
    );
    validateApproval(approval, DateTime.now().toUtc());
    final book = _Journal(_file, false);
    book.state['checkedUtc'] = approval['checkedUtc'];
    final result = await _run(pairs, book, _Transport(key, null));
    stdout.writeln(jsonEncode(result));
    if (!result['complete']) {
      await stdout.flush();
      exit(1);
    }
  } on Object {
    stderr.writeln(
      'H7 fixed-01 stopped. Do not retry. Inspect the local claim and ledger.',
    );
    exitCode = 1;
  }
}
