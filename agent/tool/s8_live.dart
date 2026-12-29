// Explicit opt-in only. Uses a fresh synthetic workspace and the production
// Genkit adapter. The trace never serializes headers or error responses.
import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';
import '../test/support/library_commands.dart';

/// This legacy runner accepts only sanitized adapter receipts. Never decode
/// provider bodies here, even for a successful request.
class SmokeMeter extends http.BaseClient {
  SmokeMeter(this.output, this.client);
  final File output;
  final http.Client client;
  int sent = 0;
  void log(Json data) => output.writeAsStringSync(
    '${jsonEncode(data)}\n',
    mode: FileMode.append,
    flush: true,
  );

  void record(Json usage) {
    final attempt = usage['attempt'] as Json;
    log({
      'call': attempt['sequence'],
      for (final k in [
        'role',
        'model',
        'responseModel',
        'status',
        'startedAt',
        'elapsedMs',
        'queueMs',
        'httpStatus',
        'finishReason',
        'parameterDigest',
        'capabilityVersion',
        'systemFingerprint',
      ])
        k: attempt[k],
      'request': {
        for (final k in [
          'model',
          'max_tokens',
          'temperature',
          'top_p',
          'reasoning_effort',
        ])
          if (attempt['request']?.containsKey(k) == true)
            k: attempt['request'][k],
        'thinking': {'type': attempt['request']?['thinking']?['type']},
        'response_format': {
          'type': attempt['request']?['response_format']?['type'],
        },
      },
      'usage': {
        for (final k in ['currency', 'priceVersion', 'estimatedCost', 'cost'])
          if (usage.containsKey(k)) k: usage[k],
        for (final k in [
          'inputTokens',
          'outputTokens',
          'totalTokens',
          'cachedInputTokens',
          'uncachedInputTokens',
          'reasoningTokens',
        ])
          if (usage[k] is int) k: usage[k],
      },
    });
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (sent >= 8 ||
        request.method != 'POST' ||
        request.url != Uri.parse('https://api.deepseek.com/chat/completions')) {
      throw StateError('Outside smoke budget or provider');
    }
    sent++;
    request.followRedirects = false;
    return client.send(request);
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
  final client = SmokeMeter(trace, http.Client());
  final dir = root.createTempSync('live-');
  final db = SqliteLibrary.open(dir);
  final service = LibraryService(
    db,
    model: DeepSeekNovelModel(
      client: client,
      apiKey: Platform.environment['DEEPSEEK_API_KEY']!,
      onAttempt: client.record,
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
      'eventCount': (db.impacts(w)['events'] as List).length,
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
