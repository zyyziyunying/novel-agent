import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:novel_agent/src/harness/harness.dart';
import 'package:novel_agent/src/harness/skills.dart';
import 'package:novel_agent/src/model.dart' show OfflineDecisionModel;
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';
import 'door.dart';

Json prompt(Json wire) {
  final content = wire['messages'].singleWhere(
    (m) => m['role'] == 'user',
  )['content'];
  return jsonDecode(
        content is String
            ? content
            : (content as List).map((m) => m['text']).join(),
      )
      as Json;
}

http.Response reply(Object output, {String finish = 'stop'}) =>
    http.Response.bytes(
      utf8.encode(
        jsonEncode({
          'model': 'deepseek-flash',
          'choices': [
            {
              'index': 0,
              'finish_reason': finish,
              'message': {
                'role': 'assistant',
                'content': jsonEncode(output),
                'reasoning_content': 'NEVER_STORE',
              },
            },
          ],
          'usage': {'prompt_tokens': 103, 'completion_tokens': 16},
        }),
      ),
      200,
      headers: {'content-type': 'application/json'},
    );

void main() {
  test('实际 Genkit 消息逐轮绑定所读方法、引文和回复，旧讨论只提供参数', () async {
    final sends = <Json>[];
    final model = OfflineDecisionModel(
      work: 'book',
      overrides: {'maxOutputTokens': 321},
      respond: (wire) async {
        sends.add(wire);
        final input = prompt(wire);
        final history = input['history'] as List;
        if (history.isEmpty) return reply(tool('skill', methods.first.pin));
        if (history.last['decision']['name'] == 'skill') {
          return reply(tool('read', input['catalog'].first));
        }
        return reply(await doorPolicy(input));
      },
    );
    final h = scene(model: model);
    final result = await h.start();
    expect(result['refs'], ['ref-4'], reason: h.trace.toString());
    expect(sends, hasLength(3));
    final events = h.trace.where((e) => e['kind'] == 'decide').toList();
    for (final (i, wire) in sends.indexed) {
      expect(wire['max_tokens'], 321);
      expect(wire.containsKey('tools'), isFalse);
      expect(prompt(wire), events[i]['input']);
      expect(events[i]['binding']['role']['role'], 'discussion');
      expect(events[i]['action'], i + 1);
      expect(jsonEncode(wire), isNot(contains('纸鹤折痕')));
      expect(jsonEncode(wire).contains('隔墙的她'), i > 0);
      expect(jsonEncode(wire).contains(unique), i == 2);
    }
    final logs = jsonEncode(h.trace);
    expect(logs, isNot(contains('NEVER_STORE')));
    expect(logs, isNot(contains('synthetic-h1-no-provider')));
    expect(
      h.trace
          .where((e) => e['kind'] == 'usage')
          .map((e) => e['usage']['inputTokens']),
      [103, 103, 103],
    );
  });

  for (final (label, output, finish) in <(String, Object, String)>[
    ('多动作', [say('ask', '等待'), tool('selection', {})], 'stop'),
    ('未知工具', tool('sql', {}), 'stop'),
    ('写入字段', {...tool('selection', {}), 'save': true}, 'stop'),
    ('错误类型', tool('search', {'query': false}), 'stop'),
    ('缺字段', {'kind': 'answer', 'text': '缺引用字段'}, 'stop'),
    ('不完整输出', tool('selection', {}), 'length'),
    ('原生工具', tool('selection', {}), 'tool_calls'),
  ]) {
    test('$label 不执行工具，保留一次计量', () async {
      final h = scene(
        model: OfflineDecisionModel(
          work: 'book',
          respond: (_) async => reply(output, finish: finish),
        ),
      );
      expect((await h.start())['kind'], 'stopped');
      expect(h.trace.where((e) => e['kind'] == 'observed'), isEmpty);
      expect(
        h.trace.singleWhere(
          (e) => e['kind'] == 'usage',
        )['usage']['attempt']['sent'],
        isTrue,
      );
    });
  }

  test('失败显式重试，绑定与报文不变，完成后重复请求不再派发', () async {
    final wires = <Json>[];
    final h = scene(
      model: OfflineDecisionModel(
        work: 'book',
        respond: (wire) async {
          wires.add(wire);
          return wires.length == 1
              ? http.Response('{}', 429)
              : reply(say('answer', '已查明'));
        },
      ),
    );
    final failed = await h.start();
    expect(failed['retryable'], true, reason: h.trace.toString());
    final result = await h.retry('retry-1');
    expect(result['kind'], 'answer');
    expect(await h.retry('retry-1'), result);
    expect(await h.start(), failed);
    expect(wires, hasLength(2));
    expect(wires.first, wires.last);
    final calls = h.trace.where((e) => e['kind'] == 'decide');
    expect(calls.map((e) => e['action']), [1, 1]);
    expect(calls.map((e) => e['attempt']), [1, 2]);
    expect(calls.first['binding'], calls.last['binding']);
  });
  test('模拟 HTTP 实际发送前收权，零派发', () async {
    var sent = 0;
    late Harness h;
    h = scene(
      model: OfflineDecisionModel(
        work: 'book',
        respond: (_) async {
          sent++;
          return reply(say('answer', '已发送'));
        },
      ),
      onEvent: (e) {
        if (e == 'beforeSend') h.revoke(2);
      },
    );
    expect((await h.start())['reason'], 'revoked');
    expect(sent, 0);
    await Future<void>.delayed(Duration.zero);
    expect(sent, 0);
  });
  test('发送期间停止，迟到的工具申请不执行，用量仍能回看', () async {
    final settled = Completer<void>(),
        sent = Completer<void>(),
        lateReply = Completer<http.Response>();
    final h = scene(
      onEvent: (e) {
        if (e == 'usage') settled.complete();
      },
      model: OfflineDecisionModel(
        work: 'book',
        respond: (_) async {
          sent.complete();
          return lateReply.future;
        },
      ),
    );
    final future = h.start();
    await sent.future;
    h.stop();
    expect((await future)['reason'], 'cancelled');
    lateReply.complete(reply(tool('selection', {})));
    await settled.future;
    expect(
      h.trace.singleWhere((e) => e['kind'] == 'usage')['usage']['outputTokens'],
      16,
    );
    expect(h.trace.where((e) => e['kind'] == 'request'), isEmpty);
  });
}
