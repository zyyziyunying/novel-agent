// Shared wire contract for the Sol-only, bounded prefix experiment.
import 'dart:convert';
import 'package:novel_contracts/novel_contracts.dart';

import 'openai_context.dart';
import 'openai_responses.dart';

const _mode = {'mode': 'explicit'};
const _countFields = {'input', 'model', 'text', 'reasoning', 'truncation'};
const _generationFields = {
  ..._countFields,
  'store',
  'service_tier',
  'max_output_tokens',
};

void _check(bool ok) {
  if (!ok) throw const FormatException('显式缓存离线对照不匹配');
}

/// The first four stable boundaries in the five-decision leader fixture.
/// No inference about actual prefix token length, writes or lookup success.
Json explicitBody(Json b, {required bool count}) {
  object(b, count ? _countFields : _generationFields);
  _check(b['model'] == OpenAiWriter.sol.id && b['truncation'] == 'disabled');
  if (!count) {
    _check(
      b['store'] == false &&
          b['service_tier'] == 'default' &&
          b['max_output_tokens'] == 2048,
    );
  }
  final view = simulationProjection(b);
  final messages = (b['input'] as List).cast<Json>();
  _check(messages.length == 3 + (view['history'] as List).length);
  final lead = view.containsKey('collaboration');
  _check(!lead || messages.length <= 7);
  final input = List<Json>.of(messages);
  for (var i = 1; lead && i <= 4 && i < input.length - 1; i++) {
    input[i] = {
      'role': 'user',
      'content': [
        {
          'type': 'input_text',
          'text': messages[i]['content'],
          'prompt_cache_breakpoint': _mode,
        },
      ],
    };
  }
  return {...b, 'input': input, if (!count) 'prompt_cache_options': _mode};
}

/// Independently unwrap content before giving the simulation its usual
/// input. Missing marks, implicit fallback and extra fields must fail.
Json restoreEvents(Json c, {required bool count}) {
  final out = Map.of(c);
  if (!count) {
    _check(jsonEncode(out.remove('prompt_cache_options')) == jsonEncode(_mode));
  }
  final input = List<Json>.from(c['input']);
  final marked = <int>[];
  for (final (i, msg) in input.indexed) {
    if (msg['content'] is String) continue;
    object(msg, {'role', 'content'});
    _check(i > 0 && i < input.length - 1 && msg['role'] == 'user');
    final part = object((msg['content'] as List).single, {
      'type',
      'text',
      'prompt_cache_breakpoint',
    });
    _check(
      part['type'] == 'input_text' &&
          part['text'] is String &&
          jsonEncode(part['prompt_cache_breakpoint']) == jsonEncode(_mode),
    );
    input[i] = {'role': 'user', 'content': part['text']};
    marked.add(i);
  }
  out['input'] = input;
  final view = simulationProjection(out);
  final expected = view.containsKey('collaboration')
      ? (input.length - 2).clamp(0, 4)
      : 0;
  _check(
    marked.length == expected && marked.indexed.every((e) => e.$1 + 1 == e.$2),
  );
  _check(jsonEncode(explicitBody(out, count: count)) == jsonEncode(c));
  return out;
}

void checkPair(Json count, Json generation) {
  final b = restoreEvents(count, count: true);
  final g = restoreEvents(generation, count: false);
  _check(jsonEncode(generationBody(b, 2048)) == jsonEncode(g));
  _check(jsonEncode(count['input']) == jsonEncode(generation['input']));
}

void checkContinuation(Json previous, Json current) {
  final first = restoreEvents(previous, count: false);
  final next = restoreEvents(current, count: false);
  _check(jsonEncode(first['text']) == jsonEncode(next['text']));
  final prior = (previous['input'] as List)
      .take(previous['input'].length - 1)
      .toList();
  _check(
    jsonEncode(prior) ==
        jsonEncode((current['input'] as List).take(prior.length).toList()),
  );
}
