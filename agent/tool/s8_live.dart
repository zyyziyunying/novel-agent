// Explicit opt-in only. Uses a fresh synthetic workspace and the production
// Genkit adapter. The trace never serializes headers or error responses.
import 'dart:convert';
import 'dart:io';
import 'package:genkit/genkit.dart';
import 'package:genkit_openai/genkit_openai.dart';
import 'package:http/http.dart' as http;
import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';
import '../test/support/library_commands.dart';

class _Meter extends http.BaseClient {
  _Meter(this.output);
  final File output;
  final client = http.Client();
  int sent = 0;
  void log(Json j) => output.writeAsStringSync(
    '${jsonEncode(j)}\n',
    mode: FileMode.append,
    flush: true,
  );
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (sent >= 8 ||
        request.url.scheme != 'https' ||
        request.url.host != 'api.deepseek.com' ||
        request is! http.Request) {
      throw StateError('Outside smoke budget or provider');
    }
    final id = ++sent;
    request.followRedirects = false;
    final data = jsonDecode(utf8.decode(request.bodyBytes)) as Json;
    log({
      'call': id,
      'request': {
        for (final k in [
          'model',
          'messages',
          'max_tokens',
          'reasoning_effort',
          'response_format',
        ])
          if (data.containsKey(k)) k: data[k],
      },
    });
    final sw = Stopwatch()..start();
    try {
      final res = await client.send(request);
      final bytes = await res.stream.toBytes();
      final reply = res.statusCode == 200
          ? jsonDecode(utf8.decode(bytes)) as Json
          : null;
      log({
        'response': id,
        'status': res.statusCode,
        'ms': sw.elapsedMilliseconds,
        if (reply != null) ...{
          'model': reply['model'],
          'usage': reply['usage'],
          'choices': reply['choices'],
        },
      });
      return http.StreamedResponse(
        Stream.value(bytes),
        res.statusCode,
        headers: res.headers,
        request: request,
        reasonPhrase: res.reasonPhrase,
      );
    } on Object catch (e) {
      log({'response': id, 'transport': e.runtimeType.toString()});
      rethrow;
    }
  }

  @override
  void close() => client.close();
}

Future<void> main(List<String> args) async {
  if (args.length != 1 ||
      args.single != '--live' ||
      (Platform.environment['DEEPSEEK_API_KEY'] ?? '').isEmpty) {
    throw StateError(
      'Explicit --live and a configured Agent environment required.',
    );
  }
  final root = Directory('.local/s8')..createSync(recursive: true);
  final trace = File('${root.path}/live.jsonl')..createSync(exclusive: true);
  final client = _Meter(trace);
  final dir = root.createTempSync('live-');
  final db = SqliteLibrary.open(dir);
  final ai = Genkit(isDevEnv: false, plugins: [deepSeek(httpClient: client)]);
  final service = LibraryService(
    db,
    model: DeepSeekNovelModel(
      ai,
      modelName: Platform.environment['DEEPSEEK_MODEL'] ?? 'deepseek-flash',
    ),
  );
  const w = 'work-a';
  final sample = jsonDecode(File('tool/s8/case.json').readAsStringSync());
  Future<void> act(String op, Json data) => service.executeChange(
    command(
      'live-${db.revision}',
      db.revision,
      op,
      data,
      target: CommandTarget.work(w),
    ),
  );
  Future<Json> run(String id, String kind, Json options) async {
    final report = await db.runWorkflow(
      WorkflowRequest.fromJson({
        'work': w,
        'kind': kind,
        'options': options,
        'id': id,
        'revision': db.revision,
      }),
      service,
    );
    final result = report['runs'].single as Json;
    final states = [
      for (final s in result['steps']) [s['role'], s['status']],
    ];
    client.log({'task': id, 'states': states, 'covered': db.covered(w)});
    stdout.writeln('$id $states');
    if (states.any((s) => s[1] != 'completed')) {
      throw StateError('incomplete step');
    }
    return result;
  }

  try {
    await service.executeChange(createWork());
    await service.executeChange(createLibrary(db.revision));
    final docs = {'渡口摆渡规矩': '末班船只验木牌，摆渡人敲三下船舷才开船。', '雪岭驿站': '雪岭驿站只在冬天开放。'};
    for (final e in docs.entries) {
      final spec = saveDocument(db.revision, documentId: e.key, body: e.value);
      await service.executeChange(
        command('material-${db.revision}', db.revision, 'saveDocument', {
          ...spec.payload,
          'version': {
            ...spec.payload['version'] as Json,
            'title': e.key,
            'description': e.key,
            'tags': [e.key],
          },
        }, target: spec.target),
      );
    }
    await act('setKnowledgeLinks', {
      'links': [
        {
          'libraryId': 'library-a',
          'versions': {for (final key in docs.keys) key: 'v1'},
        },
      ],
    });
    for (final (i, text) in [
      sample['chapters'][0],
      sample['edits']['sealed'],
    ].indexed) {
      await act('createChapter', {
        'chapterId': 'c$i',
        'title': '渡口来信 ${i + 1}',
      });
      await act('saveChapter', {'chapterId': 'c$i', 'body': text});
    }
    await run('seed', 'memory', {});
    final plan = await run('outline', 'plan', {
      'first': 3,
      'count': 1,
      'instruction': '林舟持未拆的信赶末班船，使用渡口摆渡规矩，只推演关键点，不揭露寄信人。',
    });
    await act('choosePlan', {
      'version': plan['steps'].single['output']['plans'].single['version'],
    });
    final draft = await run('draft', 'write', {
      'instruction':
          '紧接前文，按渡口摆渡规矩写林舟出示木牌，听到三下敲击后登船。信始终密封，不揭示寄信人，不新增人物姓名。只写约200字。',
      'reviews': ['continuity', 'style'],
      'withhold': (sample['expected']['live']['forbidden'] as List).join('、'),
    });
    await act('acceptProposal', {'proposalId': draft['proposal']});
    await run('next', 'memory', {});
    client.log({
      'result': 'completed',
      'calls': client.sent,
      'events': db.impacts(w)['events'],
    });
  } on Object catch (e) {
    client.log({
      'result': 'incomplete',
      'type': e.runtimeType.toString(),
      'calls': client.sent,
    });
    exitCode = 1;
  } finally {
    client.close();
    db.close();
    dir.deleteSync(recursive: true);
  }
}
