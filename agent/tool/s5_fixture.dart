// Offline-only bridge. The SDK receives a MockClient even on the error paths.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';

const inputTokens = 1000;
const outputTokens = 512;

final preview = deepSeekSettings().preview(
  SettingsPreviewRequest.fromJson({'kind': 'settings'}),
);

Json describe() => {
  'dart': Platform.version.split(' ').first,
  'roles': {
    for (final role in preview.roles)
      if ({ModelRole.write, ModelRole.edit}.contains(role.role))
        role.role.name: role.toJson(),
  },
  'priceVersion': referencePriceVersion,
  'rates': {
    for (final e in referenceRates.entries)
      e.key: {'miss': e.value.miss, 'output': e.value.output},
  },
  'mockInput': inputTokens,
  'mockOutput': outputTokens,
};

Future<Json> respond(Json request) async {
  if (request['op'] == 'describe') return describe();
  final role = ModelRole.parse(request['role']);
  final edit = role == ModelRole.edit;
  final settings = preview.roles.singleWhere((r) => r.role == role);
  if ((!edit && role != ModelRole.write) ||
      request['digest'] != settings.parameters.digest) {
    throw const FormatException();
  }
  final prompt = object(request['prompt'], {
    'instruction',
    'setting',
    'time',
    'viewpoint',
    'context',
    'required',
    'optional',
    'minHan',
    'maxHan',
    if (edit) ...{'original', 'start', 'end'},
  });
  final instruction =
      '${prompt["instruction"]}\n'
      '本次以${edit ? "改后全文" : "正文"} ${prompt["minHan"]}–${prompt["maxHan"]} 个汉字为准。';
  final context = {...prompt}..remove('instruction');
  if (edit) {
    final runes = (prompt['original'] as String).runes.toList();
    context['selection'] = String.fromCharCodes(
      runes.sublist(prompt['start'], prompt['end']),
    );
  }
  final fault = request['fault'];
  final reply = readText(request['reply']);
  final simulated = fault == 'truncated'
      ? String.fromCharCodes(reply.runes.take(30))
      : reply;
  late List messages;
  final client = MockClient((r) async {
    if (fault == 'timeout') throw TimeoutException('fixture');
    final body = {
      'model': 'fixture',
      if (fault != 'unknown')
        'usage': {
          'prompt_tokens': inputTokens,
          'completion_tokens': outputTokens,
          'total_tokens': inputTokens + outputTokens,
        },
      'choices': [
        {
          'index': 0,
          'finish_reason': switch (fault) {
            'truncated' => 'length',
            'blocked' => 'content_filter',
            _ => 'stop',
          },
          'message': {
            'role': 'assistant',
            'content': jsonEncode({'title': '样稿', 'body': simulated}),
            'reasoning_content': 'S5_REASONING_CANARY',
          },
        },
      ],
    };
    return http.Response.bytes(
      utf8.encode(jsonEncode(body)),
      fault == 'failed' ? 429 : 200,
      headers: {'content-type': 'application/json'},
    );
  });
  final model = DeepSeekNovelModel(
    apiKey: 'S5_CREDENTIAL_CANARY',
    client: client,
    preview: preview,
    beforeSend: (_, m) => messages = m,
  );
  try {
    final draft = await model.write(context, instruction, edit: edit);
    return {
      'status': 'success',
      'text': draft.body,
      'usage': draft.usage,
      'messages': messages,
    };
  } on DeepSeekFailure catch (e) {
    final attempt = e.usage['attempt'];
    if (attempt['sent'] != true) rethrow;
    final status = switch (attempt['finishReason']) {
      'length' => 'truncated',
      'content_filter' => 'blocked',
      _ => fault == 'timeout' ? 'timeout' : 'failed',
    };
    return {
      'status': status,
      if (status == 'truncated') 'text': simulated,
      'usage': e.usage,
      'messages': messages,
    };
  } finally {
    client.close();
  }
}

Future<void> main() async {
  await for (final line
      in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    try {
      stdout.writeln(jsonEncode(await respond(jsonDecode(line) as Json)));
    } on Object {
      stderr.writeln('离线请求格式、冻结参数或适配器校验失败');
      exitCode = 1;
      return;
    }
  }
}
