// One fixed S8.2 batch. H6, the viewer and the service never import this CLI.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_agent/src/harness/trial.dart';
import 'package:novel_agent/src/model.dart';
import 'package:novel_contracts/novel_contracts.dart';

part 'l0_journal.dart';

const _batch = 'l0-ferry-01';
const _url = 'https://api.deepseek.com/chat/completions';
const _alias = 'deepseek-flash';
const _expires = '2027-01-06T00:00:00Z';
const _context = 1048576;
const _output = 4096;
const _threshold = 8192;
const _limit = 2200000;
const _wireHashes = [
  '3950e949535ef2d023c3cc13d9d47d2cd5d72953b315d92ab1a2efbaf2f486a5',
  '14e3de5d55261f71baf7d26fea4eb498928269ffb821bbb998d37861050f7048',
];
int get _reserve => trialMicroCny(_context, _output);
int get _firstLimit => trialMicroCny(_threshold, _output);

void _require(bool condition, String reason) {
  if (!condition) throw Denied(reason);
}

String _sha(List<int> bytes) => sha256.convert(bytes).toString();

// Materialize both SDK bodies offline before authorization. No provider key
// enters Genkit and no SDK retry path is attached to the live socket.
Future<Json> l0Plan() async {
  final base = trialPlan(TrialBatch.l0);
  _require(
    digest(base) ==
        'bb78750db472e8f6a8916bb067c2ad174ce30843dd5a096edd976786560eb5a0',
    'baseline',
  );
  final calls = <Json>[];
  for (final (i, task) in (base['tasks'] as List).indexed) {
    final binding = task['bindings']['write'];
    final preview = deepSeekSettings().preview(
      SettingsPreviewRequest.fromJson({
        'kind': 'settings',
        'temporary': {
          'roles': {'write': binding['role']['parameters']},
        },
      }),
    );
    _require(preview.previewDigest == binding['preview'], 'settings');
    String? before;
    await OfflineDecisionModel.smoke(
      preview,
      task['question'],
      (role, messages) {
        _require(role == ModelRole.write, 'role');
        before = digest(messages);
      },
      (body) async {
        final bytes = utf8.encode(jsonEncode(body));
        _require(
          calls.length == i &&
              digest(body) == _wireHashes[i] &&
              before == digest(body['messages']) &&
              bytes.length <= _threshold,
          'wire',
        );
        calls.add({
          'id': task['id'],
          'binding': binding,
          'body': body,
          'bytes': bytes.length,
          'sha256': _sha(bytes),
        });
        return mockReply(body);
      },
    );
  }
  _require(
    calls.length == 2 &&
        _reserve == 2129920 &&
        _firstLimit == 49152 &&
        _reserve + _firstLimit <= _limit,
    'budget',
  );
  return {
    'batch': _batch,
    'base': 'df27484',
    'h6': digest(base),
    'source': {
      for (final file in [
        'agent/tool/l0.dart',
        'agent/tool/l0_journal.dart',
        'agent/lib/src/harness/protocol.dart',
        'packages/novel_contracts/lib/src/workspace.dart',
      ])
        file: _sha(File(file).readAsBytesSync()),
    },
    'providerVersion': 'DeepSeek-V4.1-Flash-1214',
    'endpoint': _url,
    'currency': 'CNY',
    'perMillion': base['perMillion'],
    'requests': 2,
    'retries': 0,
    'callMs': 90000,
    'batchMs': 180000,
    'inputReservePerCall': _context,
    'stopAboveInput': _threshold,
    'maxOutputPerCall': _output,
    'reserveMicroCny': _reserve,
    'serialMaxMicroCny': _reserve + _firstLimit,
    'limitMicroCny': _limit,
    'expiresUtc': _expires,
    'calls': calls,
  };
}

String _root() => Directory.current.resolveSymbolicLinksSync();
String approvalId(Json plan) => digest([plan, _root()]);

// The operator supplies this acknowledgement only after author consent and
// a fresh tariff check. It is not a remote identity or signature service.
DateTime verifyApproval(Json plan, String line, DateTime now) {
  final approval = object(jsonDecode(line), {
    'approve',
    'checkedUtc',
    'priceVerified',
    'maxMicroCny',
  });
  final checked = DateTime.parse(approval['checkedUtc']);
  _require(
    approval['approve'] == approvalId(plan) &&
        approval['priceVerified'] == true &&
        approval['maxMicroCny'] == _limit &&
        checked.isUtc &&
        !now.isBefore(checked) &&
        now.difference(checked) < const Duration(minutes: 10) &&
        now.isBefore(DateTime.parse(_expires)),
    'approval',
  );
  return checked;
}

Future<void> main(List<String> args) async {
  try {
    final local = Directory('${_root()}/.local');
    if (args.length == 1 && args.single == 'inspect') {
      stdout.writeln(jsonEncode(_Journal(local, false).read()));
      return;
    }
    if (args.length > 1 ||
        args.isNotEmpty && !{'plan', 'execute'}.contains(args.single)) {
      throw const Denied('command');
    }
    final plan = await l0Plan();
    if (args.isEmpty || args.single == 'plan') {
      stdout.writeln(
        jsonEncode({
          'approvalId': approvalId(plan),
          'digest': digest(plan),
          ...plan,
        }),
      );
      return;
    }
    _require(
      Platform.script.toFilePath() == '${_root()}/agent/tool/l0.dart',
      'root',
    );
    final line = stdin.readLineSync() ?? '';
    final checked = verifyApproval(plan, line, DateTime.now().toUtc());
    local.createSync();
    final report = await _run(plan, _Journal(local, false), null, () {
      return Platform.environment['DEEPSEEK_API_KEY'] ?? '';
    }, checked: checked);
    stdout.writeln(jsonEncode(report));
    if (report['complete'] != true) exitCode = 1;
  } on Object catch (e) {
    stderr.writeln('L0 未完成（${e is Denied ? e.reason : "invalid"}）。禁止补发，请先核账。');
    exitCode = 64;
  }
}

// Integration tests can only send to IPv4 loopback with a synthetic key.
// A rehearsal can neither occupy nor consume a live authorization.
Future<Json> rehearseL0(
  Directory temp,
  int port, {
  int callMs = 90000,
  int batchMs = 180000,
  void Function()? onCredential,
}) async => _run(
  await l0Plan(),
  _Journal(temp, true),
  port,
  () {
    onCredential?.call();
    return 'fixture-only-secret';
  },
  callMs: callMs,
  batchMs: batchMs,
);
Json inspectRehearsal(Directory temp) => _Journal(temp, true).read();

Future<Json> _run(
  Json plan,
  _Journal journal,
  int? port,
  String Function() credential, {
  DateTime? checked,
  int callMs = 90000,
  int batchMs = 180000,
}) async {
  final clock = Stopwatch()..start();
  final live = port == null;
  _require(live != journal.mock, 'mode');
  final uri = live
      ? Uri.parse(_url)
      : Uri(
          scheme: 'http',
          host: '127.0.0.1',
          port: port,
          path: '/chat/completions',
        );
  journal.claim(plan, checked);
  final key = credential();
  _require(RegExp(r'^[a-zA-Z0-9._-]{12,512}$').hasMatch(key), 'credential');
  var spent = 0;
  final seen = <String>{};
  for (var i = 0; i < 2; i++) {
    final call = plan['calls'][i];
    final bytes = utf8.encode(jsonEncode(call['body']));
    final start = clock.elapsedMilliseconds;
    final deadline = (start + callMs).clamp(0, batchMs);
    int remaining() {
      final time = deadline - clock.elapsedMilliseconds;
      if (live) {
        final expiry = DateTime.parse(
          _expires,
        ).difference(DateTime.now().toUtc()).inMilliseconds;
        return expiry < time ? expiry : time;
      }
      return time;
    }

    _require(
      remaining() > 0 &&
          spent + _reserve <= _limit &&
          _sha(bytes) == call['sha256'] &&
          digest(call['body']) == _wireHashes[i],
      'preflight',
    );
    journal.reserve(i, spent);
    final client = HttpClient()
      ..autoUncompress = false
      ..findProxy = (_) => 'DIRECT';
    Json? usage;
    Json? evidence;
    Json? draft;
    int? http;
    String? finish;
    bool? matched;
    String state = 'transport';
    try {
      void checkTime() {
        if (remaining() <= 0) throw const Denied('timeout');
      }

      Future<Json> post() async {
        checkTime();
        final request = await client.postUrl(uri);
        checkTime();
        request.followRedirects = false;
        request.persistentConnection = false;
        request.headers.contentType = ContentType.json;
        request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $key');
        request.contentLength = bytes.length;
        request.add(bytes);
        final response = await request.close();
        http = response.statusCode;
        _require(http == 200, 'http');
        final data = BytesBuilder(copy: false);
        await for (final chunk in response) {
          _require(data.length + chunk.length <= 1048576, 'oversize');
          data.add(chunk);
        }
        checkTime();
        return jsonDecode(utf8.decode(data.takeBytes())) as Json;
      }

      final raw = await post().timeout(Duration(milliseconds: remaining()));
      evidence = _evidence(raw, key);
      matched = raw['model'] == _alias;
      _require(matched, 'model');
      if (evidence['id'] != null) {
        _require(seen.add(evidence['id']), 'duplicate');
      }
      state = 'usage';
      usage = _counts(raw['usage']);
      _require(
        raw['error'] == null &&
            raw['object'] == 'chat.completion' &&
            evidence['id'] != null,
        'envelope',
      );
      final reasoning = usage['reasoning'];
      _require(
        i == 0
            ? reasoning == null || reasoning == 0
            : reasoning is int && reasoning > 0,
        'thinking',
      );
      state = 'choice';
      final choice = (raw['choices'] as List).single as Json;
      finish =
          const {
            'stop',
            'length',
            'content_filter',
            'insufficient_system_resource',
            'tool_calls',
          }.contains(choice['finish_reason'])
          ? choice['finish_reason']
          : 'unknown';
      _require(usage['input'] <= _threshold, 'input');
      _require(finish == 'stop', 'incomplete');
      state = 'draft';
      final message = choice['message'] as Json;
      _require(
        choice['index'] == 0 &&
            message['role'] == 'assistant' &&
            message['tool_calls'] == null &&
            message['function_call'] == null &&
            message['refusal'] == null,
        'choice',
      );
      if (i == 0) {
        _require(
          message['reasoning_content'] == null ||
              message['reasoning_content'] == '',
          'thinking',
        );
      }
      final parsed = draftSchema.parse(jsonDecode(message['content'])).toJson();
      _require(!jsonEncode(parsed).contains(key), 'sensitive');
      checkTime();
      draft = parsed;
      state = 'ok';
    } on TimeoutException {
      state = 'timeout';
    } on Denied catch (e) {
      state = e.reason;
    } on Object {
      // Retain only the phase. Provider errors and reasoning are never logged.
    } finally {
      client.close(force: true);
    }
    if (remaining() <= 0 || state == 'timeout') {
      state = 'timeout';
      usage = null;
      draft = null;
    }
    journal.settle(i, {
      'state': state,
      'elapsedMs': clock.elapsedMilliseconds - start,
      'http': http,
      'matched': matched,
      'evidence': evidence,
      'finish': finish,
      'usage': usage,
      'draft': draft,
    });
    if (state != 'ok') break;
    spent += usage!['ceilingMicroCny'] as int;
  }
  return journal.read();
}

// This allowlist also preserves usable counters on a rejected receipt.
Json _evidence(Json raw, String key) {
  String? identifier(dynamic x) =>
      x is String &&
          RegExp(r'^[A-Za-z0-9_.:-]{1,128}$').hasMatch(x) &&
          !x.contains(key)
      ? x
      : null;
  final u = raw['usage'];
  Json numbers(dynamic source, List<String> fields) => {
    if (source is Json)
      for (final name in fields)
        if (source[name] is int) name: source[name],
  };
  return {
    'id': identifier(raw['id']),
    'model': identifier(raw['model']),
    'system_fingerprint': identifier(raw['system_fingerprint']),
    if (u is Json)
      'usage': {
        ...numbers(u, [
          'prompt_tokens',
          'completion_tokens',
          'total_tokens',
          'prompt_cache_hit_tokens',
          'prompt_cache_miss_tokens',
        ]),
        'prompt_tokens_details': numbers(u['prompt_tokens_details'], [
          'cached_tokens',
        ]),
        'completion_tokens_details': numbers(u['completion_tokens_details'], [
          'reasoning_tokens',
          'safety_tokens',
        ]),
        'server_tool_use': numbers(u['server_tool_use'], [
          'tool_search',
          'tool_fetch',
          'tool_image_search',
        ]),
      },
  };
}

Json _counts(Json u) {
  final input = u['prompt_tokens'],
      output = u['completion_tokens'],
      total = u['total_tokens'];
  final hit = u['prompt_cache_hit_tokens'],
      miss = u['prompt_cache_miss_tokens'];
  final safety = u['completion_tokens_details']?['safety_tokens'] ?? 0;
  _require(
    u['server_tool_use'] == null &&
        safety is int &&
        safety >= 0 &&
        output is int &&
        safety <= output,
    'usage',
  );
  final cached = u['prompt_tokens_details']?['cached_tokens'];
  final thinking = u['completion_tokens_details']?['reasoning_tokens'];
  _require(
    input is int &&
        input > 0 &&
        input <= _context &&
        output is int &&
        output > 0 &&
        output <= _output &&
        total is int &&
        total == input + output &&
        total <= _context &&
        hit is int &&
        miss is int &&
        hit >= 0 &&
        miss >= 0 &&
        hit + miss == input &&
        (cached == null || cached is int && cached == hit) &&
        (thinking == null ||
            thinking is int && thinking >= 0 && thinking + safety <= output),
    'usage',
  );
  return {
    'input': input,
    'output': output,
    'cached': hit,
    'miss': miss,
    'reasoning': thinking,
    'estimateMicroCny': trialMicroCny(input, output, cached: hit),
    'ceilingMicroCny': trialMicroCny(input, output),
  };
}
