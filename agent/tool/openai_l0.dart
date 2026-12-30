// Separate operator command. No user-provided prompt, project path, host,
// pricing, provider fallback, or automatic activation from a tariff hint.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:novel_agent/src/harness/ledger.dart' show Denied;
import 'package:novel_agent/src/harness/protocol.dart' show digest;
import 'package:novel_agent/src/openai_responses.dart';
import 'package:novel_contracts/novel_contracts.dart';

import 'l0.dart' as ferry;

const _batch = 'openai-ferry-01';
const _endpoint = 'https://api.openai.com/v1/responses';
const _expires = '2027-01-06T00:00:00Z';
const _input = 8192;
const _output = 4096;
const _cap = 307200;
const _countSeconds = 30;
const _writeSeconds = 90;
const _batchSeconds = 240;

void _check(bool valid, String why) {
  if (!valid) throw Denied(why);
}

String _root() => Directory.current.resolveSymbolicLinksSync();
String approvalId(Json plan) => digest([_root(), plan]);

Future<Json> planOpenAi() async {
  // Offline SDK assembly only. Never starts the DeepSeek executor.
  final source = await ferry.l0Plan();
  _check(
    digest(source) ==
        'd1f6aaf71abff6e4c060180ad364dfb99cb5b662399e5343a13cfe82c9fa0f01',
    'source',
  );
  final messages = <Json>[];
  for (final m in source['calls'][0]['body']['messages']) {
    final content = m['content'];
    messages.add({
      'role': m['role'],
      'content': content is String ? content : content.single['text'],
    });
  }
  final tasks = <Json>[];
  var total = 0;
  for (final model in OpenAiWriter.values) {
    final count = draftInput(model, messages);
    final generate = generationBody(count, _output);
    final reserve = model.reserve(_input, _output);
    tasks.add({
      'model': model.id,
      'ratesTenthMicroUsd': model.rates,
      'count': count,
      'generate': generate,
      'reserveMicroUsd': reserve,
    });
    total += reserve;
  }
  _check(total == 307200 && total <= _cap, 'budget');
  return {
    'batch': _batch,
    'sourcePlan': digest(source),
    'expiresUtc': _expires,
    'sources': {
      for (final path in [
        'agent/tool/openai_l0.dart',
        'agent/lib/src/openai_responses.dart',
      ])
        path: sha256.convert(File(path).readAsBytesSync()).toString(),
    },
    'countUrl': '$_endpoint/input_tokens',
    'generateUrl': _endpoint,
    'maxCounts': 2,
    'maxGenerations': 2,
    'retries': 0,
    'countSeconds': _countSeconds,
    'generateSeconds': _writeSeconds,
    'batchSeconds': _batchSeconds,
    'inputPerCall': _input,
    'outputPerCall': _output,
    'currency': 'USD',
    'worstMicroUsd': total,
    'limitMicroUsd': _cap,
    'tasks': tasks,
  };
}

DateTime verifyApproval(Json plan, String line, DateTime now) {
  final a = object(jsonDecode(line), {
    'approve',
    'maxMicroUsd',
    'checkedUtc',
    'standardRatesVerified',
    'countsAndGenerations',
  });
  final at = DateTime.parse(a['checkedUtc']);
  _check(
    a['approve'] == approvalId(plan) &&
        a['maxMicroUsd'] == _cap &&
        a['standardRatesVerified'] == true &&
        a['countsAndGenerations'] == true &&
        at.isUtc &&
        !now.isBefore(at) &&
        now.difference(at) < const Duration(minutes: 10) &&
        now.isBefore(DateTime.parse(_expires)),
    'approval',
  );
  return at;
}

// A single exclusive owner publishes successive snapshots by same-directory
// rename. Termination during receipt writing leaves the last reservation intact.
final class _Book {
  _Book(Directory base, this.mock) {
    _check(base.absolute.path == base.resolveSymbolicLinksSync(), 'directory');
    path = '${base.path}/${mock ? "mock-" : ""}$_batch';
  }
  final bool mock;
  late final String path;
  Json _data = {};
  void claim(Json plan, DateTime? checked) {
    try {
      File('$path.lock').createSync(exclusive: true);
    } on FileSystemException {
      throw const Denied('claimed');
    }
    _check(
      FileSystemEntity.typeSync('$path.json', followLinks: false) ==
          FileSystemEntityType.notFound,
      'claimed',
    );
    _data = {
      'mock': mock,
      'plan': plan,
      'approvalId': approvalId(plan),
      'checkedUtc': checked?.toIso8601String(),
      'swap': Random.secure().nextBool(),
      'attempts': <Json>[],
    };
    _save();
  }

  void _save() {
    final temp = File('$path.part')..createSync(exclusive: true);
    temp.writeAsStringSync(
      jsonEncode({'data': _data, 'hash': digest(_data)}),
      flush: true,
    );
    temp.renameSync('$path.json');
  }

  void start(OpenAiWriter model, bool counting, Json body, int reserve) {
    final rows = _data['attempts'] as List<Json>;
    final index = 2 * model.index + (counting ? 0 : 1);
    _check(
      rows.length == index &&
          rows.every((r) => r['state'] == 'ok') &&
          reserve + rows.fold<int>(0, (s, r) => s + (r['reserve'] as int)) <=
              _cap,
      'order',
    );
    rows.add({
      'model': model.id,
      'kind': counting ? 'count' : 'generate',
      'bodyHash': digest(body),
      'utc': DateTime.now().toUtc().toIso8601String(),
      'reserve': reserve,
      'state': 'unknown',
    });
    _save();
  }

  void finish(Json receipt) {
    _data['attempts'].last.addAll(receipt);
    _save();
  }

  Json read() {
    final file = File('$path.json');
    _check(file.resolveSymbolicLinksSync() == file.absolute.path, 'path');
    final record = jsonDecode(file.readAsStringSync()) as Json;
    final data = record['data'] as Json;
    _check(
      digest(data) == record['hash'] &&
          data['mock'] == mock &&
          data['approvalId'] == approvalId(data['plan']) &&
          data['plan']['batch'] == _batch,
      'integrity',
    );
    final rows = (data['attempts'] as List).cast<Json>();
    var held = 0, known = 0;
    for (final row in rows) {
      if (row['usage'] == null) {
        held += row['reserve'] as int;
      } else {
        known += row['usage']['microUsd'] as int;
      }
    }
    return {
      'batch': _batch,
      'mock': mock,
      'manifest': digest(data['plan']),
      'complete': rows.length == 4 && rows.every((r) => r['state'] == 'ok'),
      'attempts': rows,
      'swap': data['swap'],
      'heldMicroUsd': held,
      'estimateMicroUsd': known,
      'needsReconciliation': held > 0,
    };
  }
}

Json blindPair(Json report) {
  _check(report['complete'] == true, 'unfinished');
  final rows = report['attempts'];
  final a = report['swap'] ? 3 : 1;
  return {'A': rows[a]['draft'], 'B': rows[4 - a]['draft']};
}

Future<Json> _post(
  Uri uri,
  String key,
  Json body,
  int Function() left,
  Json receipt,
) async {
  final client = HttpClient()
    ..autoUncompress = false
    ..findProxy = (_) => 'DIRECT';
  void check() {
    if (left() <= 0) throw const Denied('timeout');
  }

  Future<Json> send() async {
    check();
    final req = await client.postUrl(uri);
    check();
    req.followRedirects = false;
    req.persistentConnection = false;
    req.headers.contentType = ContentType.json;
    req.headers.set('accept-encoding', 'identity');
    req.headers.set('authorization', 'Bearer $key');
    final bytes = utf8.encode(jsonEncode(body));
    req.contentLength = bytes.length;
    req.add(bytes);
    final res = await req.close();
    receipt['http'] = res.statusCode;
    _check(res.statusCode == 200, 'http');
    final buffer = BytesBuilder(copy: false);
    await for (final chunk in res) {
      _check(buffer.length + chunk.length <= 1048576, 'oversize');
      buffer.add(chunk);
    }
    check();
    return jsonDecode(utf8.decode(buffer.takeBytes())) as Json;
  }

  try {
    return await send().timeout(Duration(milliseconds: left()));
  } finally {
    client.close(force: true);
  }
}

// Keep only non-sensitive numeric counters when a reply fails validation.
// Unknown fees remain held until the operator reconciles the provider bill.
Json _counters(Object? raw) {
  Json numbers(dynamic u, List<String> fields) => {
    if (u is Json)
      for (final field in fields)
        if (u[field] is int) field: u[field],
  };
  if (raw is! Json) return {};
  return {
    ...numbers(raw, ['input_tokens', 'output_tokens', 'total_tokens']),
    ...numbers(raw['input_tokens_details'], [
      'cached_tokens',
      'cache_write_tokens',
    ]),
    ...numbers(raw['output_tokens_details'], ['reasoning_tokens']),
  };
}

Future<Json> _execute(
  Json plan,
  _Book book, {
  int? port,
  DateTime? checked,
  int? testMs,
}) async {
  _check(
    book.mock == (port != null) &&
        (book.mock || checked != null && testMs == null),
    'mode',
  );
  final clock = Stopwatch()..start();
  book.claim(plan, checked);
  final key = book.mock
      ? 'test-openai-key'
      : Platform.environment['OPENAI_API_KEY'] ?? '';
  _check(RegExp(r'^[a-zA-Z0-9._-]{12,512}$').hasMatch(key), 'credential');
  final ids = <String>{};
  for (final model in OpenAiWriter.values) {
    final task = plan['tasks'][model.index];
    var counted = 0;
    for (final counting in [true, false]) {
      final start = clock.elapsedMilliseconds;
      final duration =
          testMs ?? 1000 * (counting ? _countSeconds : _writeSeconds);
      final deadline = min(_batchSeconds * 1000, start + duration);
      int left() {
        final ms = deadline - clock.elapsedMilliseconds;
        if (book.mock) return ms;
        return min(
          ms,
          DateTime.parse(
            _expires,
          ).difference(DateTime.now().toUtc()).inMilliseconds,
        );
      }

      final body = task[counting ? 'count' : 'generate'] as Json;
      final official = Uri.parse(
        counting ? '$_endpoint/input_tokens' : _endpoint,
      );
      final target = port == null
          ? official
          : Uri(
              scheme: 'http',
              host: '127.0.0.1',
              port: port,
              path: official.path,
            );
      _check(
        left() > 0 && (counting || counted > 0 && counted <= _input),
        'preflight',
      );
      book.start(
        model,
        counting,
        body,
        counting ? 0 : model.reserve(_input, _output),
      );
      final receipt = <String, dynamic>{};
      var state = 'invalid';
      try {
        final raw = await _post(target, key, body, left, receipt);
        if (counting) {
          _check(
            raw['object'] == 'response.input_tokens' &&
                raw['error'] == null &&
                raw['input_tokens'] is int &&
                raw['input_tokens'] > 0 &&
                raw['input_tokens'] <= _input,
            'count',
          );
          counted = raw['input_tokens'];
          receipt['inputTokens'] = counted;
        } else {
          receipt['reported'] = _counters(raw['usage']);
          final id = raw['id'];
          _check(
            raw['object'] == 'response' &&
                raw['model'] == model.id &&
                raw['service_tier'] == 'default' &&
                id is String &&
                RegExp(r'^resp_[A-Za-z0-9_-]{1,160}$').hasMatch(id) &&
                !id.contains(key) &&
                ids.add(id),
            'identity',
          );
          receipt['id'] = id;
          receipt['usage'] = model.meter(raw['usage'], counted, _output);
          _check(
            receipt['usage']['output'] > receipt['usage']['reasoning'],
            'noVisibleTokens',
          );
          final draft = parseOpenAiDraft(raw).toJson();
          _check(!jsonEncode(draft).contains(key), 'sensitive');
          receipt['draft'] = draft;
        }
        state = 'ok';
      } on Denied catch (e) {
        state = e.reason;
      } on TimeoutException {
        state = 'timeout';
      } on Object {
        // Do not persist exception payloads, headers or reasoning items.
      }
      if (left() <= 0 || state == 'timeout') {
        state = 'timeout';
        receipt.clear();
      }
      book.finish({
        ...receipt,
        'state': state,
        'elapsedMs': clock.elapsedMilliseconds - start,
      });
      if (state != 'ok') return book.read();
    }
  }
  return book.read();
}

Future<Json> rehearse(Directory temp, int port, {int? timeoutMs}) async =>
    _execute(
      await planOpenAi(),
      _Book(temp, true),
      port: port,
      testMs: timeoutMs,
    );
Json inspectMock(Directory temp) => _Book(temp, true).read();

Future<void> main(List<String> args) async {
  try {
    _check(args.length <= 1, 'command');
    final command = args.isEmpty ? 'plan' : args.single;
    final base = Directory('${_root()}/.local');
    if (command == 'inspect' || command == 'review') {
      final report = _Book(base, false).read();
      stdout.writeln(
        jsonEncode(command == 'review' ? blindPair(report) : report),
      );
      return;
    }
    if (command == 'band') {
      stdout.writeln(deepSeekTimeBand(DateTime.now(), holiday: null));
      return;
    }
    _check(command == 'plan' || command == 'execute', 'command');
    final plan = await planOpenAi();
    if (command == 'plan') {
      stdout.writeln(
        jsonEncode({
          'digest': digest(plan),
          'approvalId': approvalId(plan),
          ...plan,
        }),
      );
      return;
    }
    _check(
      Platform.script.toFilePath() == '${_root()}/agent/tool/openai_l0.dart',
      'root',
    );
    final checked = verifyApproval(
      plan,
      stdin.readLineSync() ?? '',
      DateTime.now().toUtc(),
    );
    base.createSync();
    final report = await _execute(plan, _Book(base, false), checked: checked);
    stdout.writeln(
      jsonEncode({
        'complete': report['complete'],
        'heldMicroUsd': report['heldMicroUsd'],
        'estimateMicroUsd': report['estimateMicroUsd'],
      }),
    );
    if (report['complete'] != true) exitCode = 1;
  } on Object catch (e) {
    stderr.writeln(
      'OpenAI L0 未完成（${e is Denied ? e.reason : "invalid"}），不得补发。',
    );
    exitCode = 64;
  }
}
