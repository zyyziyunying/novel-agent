import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import 'support/library_commands.dart';

const _work = 'work-a';
const _task = 's6-edit';
const _case = 'tide-edit';
const _private = '未采用的资料不得进入提示';
const _archive = 'docs/research/runs/2026-12-29-s6/paths.json';

dynamic _read(String path) => jsonDecode(
  (File(path).existsSync() ? File(path) : File('../$path')).readAsStringSync(),
);

String _digest(Object data) =>
    sha256.convert(utf8.encode(jsonEncode(sortedJson(data)))).toString();

final Json _prompt = (_read('tool/s5/corpus.json') as List).singleWhere(
  (c) => c['id'] == _case,
)['prompt'];
final String _replacement = _read('tool/s5/drafts.json')[_case].first;
final String _original = _prompt['original'];
final _start = _prompt['start'] as int, _end = _prompt['end'] as int;
final _payload = <String, dynamic>{
  'chapterId': 'c',
  'instruction': _prompt['instruction'],
  'start': _start,
  'end': _end,
};

Future<void> _seed(SqliteLibrary db) async {
  final service = LibraryService(db);
  Future<Json> act(String op, Json data) => service.executeChange(
    command(op, db.revision, op, data, target: CommandTarget.work(_work)),
  );
  await service.executeChange(createWork());
  await service.executeChange(createLibrary(db.revision));
  final doc = saveDocument(db.revision, body: _prompt['setting']);
  await service.executeChange(
    command('rules', db.revision, 'saveDocument', {
      ...doc.payload,
      'version': {
        ...doc.payload['version'] as Json,
        'title': '潮声铺',
        'description': '借出声音的限制',
        'alwaysRead': false,
      },
    }, target: doc.target),
  );
  await service.executeChange(
    saveDocument(db.revision, documentId: 'other', body: _private),
  );
  await act('setKnowledgeLinks', {
    'links': [
      {
        'libraryId': 'library-a',
        'versions': {'doc-a': 'v1'},
      },
    ],
  });
  await act('createChapter', {'chapterId': 'c', 'title': '收据'});
  await act('saveChapter', {'chapterId': 'c', 'body': _original});
}

Json _userInput(Json wire) {
  final content = (wire['messages'] as List).singleWhere(
    (m) => m['role'] == 'user',
  )['content'];
  return jsonDecode(
    content is String
        ? content
        : (content as List).map((v) => v['text']).join(),
  );
}

// Only the SDK transport is substituted. Never accept an endpoint or a data
// directory from the environment. An unexpected extra send fails the test.
class _Replay {
  _Replay(this.failReview);
  final bool failReview;
  final requests = <Json>[];

  Future<http.Response> send(http.Request request) async {
    final wire = jsonDecode(utf8.decode(request.bodyBytes)) as Json;
    requests.add(wire);
    if (requests.length > 4) throw StateError('模拟请求超过上限');
    final input = _userInput(wire);
    final Json result;
    if (input.containsKey('directory')) {
      result = {
        'keys': [
          jsonEncode(['library-a', 'doc-a', 'v1']),
        ],
      };
    } else if (input.containsKey('context')) {
      result = {'title': '收据', 'body': _replacement};
    } else if (input.containsKey('candidate')) {
      if (failReview && requests.length == 3) {
        return http.Response('{}', 429);
      }
      result = {'rows': []};
    } else {
      throw StateError('未知模拟请求');
    }
    return http.Response.bytes(
      utf8.encode(
        jsonEncode({
          'model': 'deepseek-flash',
          'choices': [
            {
              'index': 0,
              'finish_reason': 'stop',
              'message': {'role': 'assistant', 'content': jsonEncode(result)},
            },
          ],
          'usage': {
            'prompt_tokens': 100,
            'completion_tokens': 20,
            'total_tokens': 120,
          },
        }),
      ),
      200,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );
  }
}

Future<Json> _run({required bool workflow, bool failReview = false}) async {
  final dir = Directory.systemTemp.createTempSync('s6-edit-');
  addTearDown(() => dir.deleteSync(recursive: true));
  final replay = _Replay(failReview);
  final client = MockClient(replay.send);
  addTearDown(client.close);
  final root = Directory('${dir.path}/data');
  var db = SqliteLibrary.open(root);
  addTearDown(() => db.close());
  LibraryService service() => LibraryService(
    db,
    model: DeepSeekNovelModel(apiKey: 'offline', client: client),
  );
  await _seed(db);
  final before = await db.load();
  final single = command(
    _task,
    db.revision,
    'proposeEdit',
    _payload,
    target: CommandTarget.work(_work),
  );
  final flow = WorkflowRequest.fromJson({
    'work': _work,
    'id': _task,
    'revision': db.revision,
    'kind': 'edit',
    'options': {
      ..._payload,
      'reviews': ['style'],
    },
  });
  Future<Json> run(WorkflowRequest q) async =>
      (await db.runWorkflow(q, service()))['runs'].single;
  void reopen() {
    db.close();
    db = SqliteLibrary.open(root);
  }

  final replays = <String, int>{};
  if (workflow) {
    var task = await run(flow);
    if (failReview) {
      expect(task['steps'].last['status'], 'failed');
      final failed = task;
      final sent = replay.requests.length;
      reopen();
      expect(await run(flow), failed);
      replays['failedReplay'] = replay.requests.length - sent;
      expect(replays['failedReplay'], 0);
      expect(replay.requests, hasLength(3));
      task = await run(
        WorkflowRequest.fromJson({
          'work': _work,
          'id': _task,
          'revision': db.revision,
          'kind': 'resume',
          'options': <String, dynamic>{},
        }),
      );
      replays['explicitResume'] = replay.requests.length - sent;
      expect(replays['explicitResume'], 1);
      expect(task['proposal'], failed['proposal']);
      expect(replay.requests.last, replay.requests[2]);
    }
    expect(task['steps'].map((s) => s['status']), [
      'completed',
      'completed',
    ], reason: task.toString());
    expect(task['steps'].map((s) => s['attempts']), [1, failReview ? 2 : 1]);
    final sent = replay.requests.length;
    reopen();
    expect(await run(flow), task);
    replays['completedReplay'] = replay.requests.length - sent;
  } else {
    expect((await service().executeChange(single))['reused'], false);
    final sent = replay.requests.length;
    reopen();
    expect((await service().executeChange(single))['reused'], true);
    replays['completedReplay'] = replay.requests.length - sent;
  }
  expect(replays['completedReplay'], 0);

  final after = await db.load();
  expect(after.revision, before.revision + 1);
  final work = after.work(_work);
  expect(
    work.chapters.single.toJson(),
    before.work(_work).chapters.single.toJson(),
  );
  expect(work.memories, isEmpty);
  final p = work.proposals.single.proposal;
  expect(p.status, 'pending');
  expect(p.body, _original.replaceRange(_start, _end, _replacement));
  final String request = p.context['taskRequest'];
  final receipt = db.receipt(request)!;
  expect(receipt.revision, after.revision);
  expect(after.receipts.keys.toSet().difference(before.receipts.keys.toSet()), {
    request,
  });
  for (final entry in before.receipts.entries) {
    expect(after.receipts[entry.key]?.toJson(), entry.value.toJson());
  }
  final details = db.taskDetails(_work, request);
  final Json snapshot = details['snapshot'];
  expect(snapshot['id'], p.context['taskSnapshotId']);
  final String binding = details['bindingId'];
  final history = db.bindingDetails(binding, work: _work, inputs: true);
  final preview = SettingsPreview.fromJson(history['preview']);
  expect(preview.valid, isTrue);
  expect(db.productOrigin(_work, 'proposal', p.id)!['binding'], binding);
  expect(history['products'].single['seq'], 2);
  final calls = (history['attempts'] as List).cast<Json>();
  final expected = [
    'selection',
    'edit',
    if (workflow) 'style',
    if (failReview) 'style',
  ];
  expect(calls.map((a) => a['role']), expected);
  expect(replay.requests, hasLength(expected.length));
  expect(
    jsonEncode([history, snapshot, replay.requests]),
    isNot(contains(_private)),
  );
  expect(
    jsonEncode(replay.requests.first),
    isNot(contains(_prompt['setting'])),
  );
  final context = _userInput(replay.requests[1])['context'];
  expect(
    context['knowledgeDocuments'].single['version']['body'],
    _prompt['setting'],
  );
  expect(context['selection']['text'], _original.substring(_start, _end));

  final events = <Json>[];
  for (final (i, call) in calls.indexed) {
    final wire = replay.requests[i];
    final failed = failReview && i == 2;
    expect(call['messages'], wire['messages']);
    expect(call['status'], failed ? 'failed' : 'completed');
    expect(call['reason'], failed ? 'http_429' : null);
    final usage = call['usage'];
    final timing = usage['attempt'];
    final params = preview.roles
        .singleWhere((r) => r.role.name == call['role'])
        .parameters;
    expect(timing['parameterDigest'], params.digest);
    expect(timing['sent'], true);
    expect(timing['httpStatus'], failed ? 429 : 200);
    expect(wire['max_tokens'], params.values['maxOutputTokens']);
    expect(wire['model'], params.values['model']);
    expect(wire['thinking'], {'type': 'disabled'});
    expect(wire.keys, isNot(contains('temperature')));
    expect(wire.keys, isNot(contains('top_p')));
    expect(usage['inputTokens'], failed ? isNull : 100);
    expect(usage['outputTokens'], failed ? isNull : 20);
    if (call['role'] == 'style') {
      final review = _userInput(wire);
      expect(review['candidate'], _replacement);
      expect(review['proposal'], p.id);
      expect(review['snapshot'], snapshot['id']);
      expect(review, call['data']);
    }
    // Selection time enters the snapshot ID. Check the link above before
    // giving just that ID a stable name in the two digests.
    String digest(Object value) => call['role'] == 'style'
        ? _digest(
            jsonDecode(
              jsonEncode(value).replaceAll(snapshot['id'], '<snapshot>'),
            ),
          )
        : _digest(value);
    events.add({
      for (final k in ['seq', 'role', 'attempt', 'units', 'status', 'reason'])
        k: call[k],
      'input': digest(call['data']),
      'wire': digest(wire),
      'parameters': timing['parameterDigest'],
      'inputTokens': usage['inputTokens'],
      'outputTokens': usage['outputTokens'],
      'elapsedMs': timing['elapsedMs'],
    });
  }
  return {
    'initial': _digest(before.toJson()),
    'request': history['request'],
    'binding': binding,
    'template': history['template'],
    'reads': snapshot['reads'],
    'attempts': events,
    'extraRequests': replays,
    'command': request,
    'receipt': receipt.toJson(),
    'proposal': p.id,
    'candidate': p.body,
    'status': p.status,
  };
}

void main() {
  for (final id in ['A', 'B', 'B-retry']) {
    test('S6 同题改写 $id 两次独立重建、重启和原编号重放', () async {
      for (var n = 0; n < 2; n++) {
        final actual = await _run(
          workflow: id != 'A',
          failReview: id == 'B-retry',
        );
        if (Platform.environment['S6_TRACE'] == '1') {
          print('S6 $id ${jsonEncode(actual)}');
        }
        final expected = _read(_archive)[id];
        for (final trace in [actual, expected]) {
          for (final event in trace['attempts']) {
            expect(event.remove('elapsedMs'), allOf(isA<int>(), isNonNegative));
          }
        }
        expect(actual, expected);
      }
    });
  }
}
