import 'dart:convert';

import 'package:genkit/genkit.dart';
import 'package:genkit_openai/genkit_openai.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:novel_agent/novel_agent.dart';
import 'package:test/test.dart';

void main() {
  test('模拟供应商只读本章和前序状态，重复引文按次序还原精确的 UTF-16 位置', () async {
    var ordinal = 2;
    final calls = <String>[];
    final client = MockClient((request) async {
      calls.add(utf8.decode(request.bodyBytes));
      return http.Response.bytes(
        utf8.encode(
          jsonEncode({
            'id': 'test',
            'object': 'chat.completion',
            'created': 1,
            'model': 'deepseek-flash',
            'choices': [
              {
                'index': 0,
                'message': {
                  'role': 'assistant',
                  'content': jsonEncode({
                    'events': [
                      {
                        'subject': '信封',
                        'property': '持有者',
                        'value': '阿岚',
                        'observer': '',
                        'actors': ['林舟', '阿岚'],
                        'operation': 'set',
                        'quote': '交信',
                        'ordinal': ordinal,
                        'dependencies': ['node-a'],
                      },
                    ],
                  }),
                },
                'finish_reason': 'stop',
              },
            ],
          }),
        ),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    addTearDown(client.close);
    final model = DeepSeekNovelModel(
      Genkit(
        isDevEnv: false,
        plugins: [deepSeek(apiKey: 'fixture', httpClient: client)],
      ),
    );
    final input = ChapterInput(
      workId: 'w',
      chapterId: 'b',
      versionId: 'v',
      title: '交接',
      number: 2,
      body: '交信？🚢交信。',
      previousId: 'node-a',
      state: {
        'key': {
          'node': 'node-a',
          'subject': '信封',
          'property': '持有者',
          'value': '林舟',
          'observer': null,
          'evidence': {'text': '上章正文不进入请求'},
        },
      },
    );
    final result = (await extractChanges(model, input)).single;
    expect(result.evidence.start, 5);
    expect(result.evidence.end, 7);
    result.evidence.verify(input.body);
    expect(result.observer, isNull);
    expect(calls.single, contains('林舟'));
    expect(calls.single, contains(input.body));
    expect(calls.single, isNot(contains('上章正文不进入请求')));
    ordinal = 3;
    await expectLater(extractChanges(model, input), throwsFormatException);
  });
}
