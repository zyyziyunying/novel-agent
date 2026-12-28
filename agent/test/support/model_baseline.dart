import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:genkit/genkit.dart';
import 'package:genkit_openai/genkit_openai.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';

/// ferry-v1. Capture the SDK's serialized input (including the injected schema)
/// without reading credentials, opening a socket or using the author's library.
Future<Map<String, Json>> captureBaseline() async {
  final captured = <String, Json>{};
  var role = '';
  final client = MockClient((request) async {
    if (captured.containsKey(role)) throw StateError('重复调用 $role');
    final body = jsonDecode(request.body) as Json;
    final messages = body.remove('messages') as List;
    captured[role] = {
      'options': body,
      'messagesSha256': sha256
          .convert(utf8.encode(jsonEncode(messages)))
          .toString(),
    };
    final result = switch (role) {
      'plan' || 'continuity' || 'style' => {'rows': []},
      'selection' => {'keys': []},
      'memory' => {'events': []},
      _ => {'title': '渡口', 'body': '林舟登船。'},
    };
    return http.Response(
      jsonEncode({
        'id': 'offline',
        'created': 1,
        'model': 'deepseek-flash',
        'object': 'chat.completion',
        'choices': [
          {
            'index': 0,
            'finish_reason': 'stop',
            'message': {'role': 'assistant', 'content': jsonEncode(result)},
          },
        ],
      }),
      200,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );
  });
  try {
    final model = DeepSeekNovelModel(
      Genkit(
        isDevEnv: false,
        plugins: [deepSeek(apiKey: 'offline', httpClient: client)],
      ),
    );
    const instruction = '写林舟登船。';
    const text = '林舟收下密封信。';
    const context = <String, dynamic>{
      'workId': 'ferry',
      'until': 1,
      'acceptedChapters': [
        {'number': 1, 'body': text},
      ],
    };
    for (role in ['plan', 'continuity', 'style']) {
      await model.performRole(
        role,
        role == 'plan'
            ? {'first': 2, 'count': 1, 'instruction': instruction}
            : {'candidate': '林舟登船。', 'instruction': instruction},
      );
    }
    role = 'selection';
    await model.selectKnowledge({'knowledgeCatalog': []}, instruction);
    role = 'write';
    await model.write(context, instruction);
    role = 'edit';
    await model.write(
      {
        ...context,
        'selection': {'start': 2, 'end': 4, 'text': '收下'},
      },
      '换个动词。',
      edit: true,
    );
    role = 'discussion';
    await model.discuss(context, '信里会是什么？');
    role = 'memory';
    await model.extractChapter(
      ChapterInput(
        workId: 'ferry',
        chapterId: 'c1',
        versionId: 'v1',
        title: '渡口',
        number: 1,
        body: text,
        previousId: null,
        state: {},
      ),
    );
    role = 'impactAdvice';
    await model.assessImpact({
      'number': 1,
      'events': [text],
    });
    for (role in ['summary', 'blurb', 'document']) {
      await model.summarize(role == 'summary' ? 'chapter' : role, [
        if (role == 'document') '木牌',
        text,
      ]);
    }
    return captured;
  } finally {
    client.close();
  }
}
