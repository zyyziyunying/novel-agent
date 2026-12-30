// Text-only Responses API draft adapter. Rates are tenths of a micro-USD
// per token, Standard short context, default cache lifetime (2026-12-30).
import 'dart:convert';

import 'package:novel_contracts/novel_contracts.dart';

import 'harness/ledger.dart' show Denied;
import 'model.dart' show ModelDraft, draftSchema;

enum OpenAiWriter {
  sol('gpt-6.2-sol', 20, 1, 25, 100),
  astra('gpt-6.3-astra', 80, 4, 100, 400);

  const OpenAiWriter(this.id, this.input, this.read, this.write, this.output);
  final String id;
  final int input, read, write, output;

  Json get rates => {
    'input': input,
    'cached': read,
    'cacheWrite': write,
    'output': output,
  };

  int reserve(int tokens, int maxOutput) =>
      (tokens * write + maxOutput * output + 9) ~/ 10;

  Json meter(Json u, int counted, int maxOutput) {
    final n = u['input_tokens'], m = u['output_tokens'];
    final cached = u['input_tokens_details']['cached_tokens'];
    final written = u['input_tokens_details']['cache_write_tokens'];
    final reasoning = u['output_tokens_details']['reasoning_tokens'];
    if (n is! int ||
        n != counted ||
        n <= 0 ||
        n > 272000 ||
        m is! int ||
        m < 0 ||
        m > maxOutput ||
        u['total_tokens'] is! int ||
        n + m != u['total_tokens'] ||
        cached is! int ||
        cached < 0 ||
        cached > n ||
        written != null &&
            (written is! int || written < 0 || written > n - cached) ||
        reasoning is! int ||
        reasoning < 0 ||
        reasoning > m) {
      throw const Denied('usage');
    }
    // Never assume a cache discount when reserving. Missing write counters
    // are conservatively priced as writes for all non-cached input.
    final writes = written ?? (n - cached);
    final units =
        (n - cached - writes) * input +
        cached * read +
        writes * write +
        m * output;
    return {
      'input': n,
      'output': m,
      'cached': cached,
      'writes': written,
      'reasoning': reasoning,
      'microUsd': (units + 9) ~/ 10,
    };
  }
}

// Counting and generation share the exact model-visible message list,
// reasoning configuration and structured output schema.
Json draftInput(OpenAiWriter model, List<Json> messages) => {
  'model': model.id,
  'input': messages,
  'reasoning': {'effort': 'high'},
  'truncation': 'disabled',
  'text': {
    'format': {
      'type': 'json_schema',
      'name': 'novel_draft',
      'strict': true,
      'schema': {
        'type': 'object',
        'additionalProperties': false,
        'properties': {
          'title': {'type': 'string'},
          'body': {'type': 'string'},
        },
        'required': ['title', 'body'],
      },
    },
  },
};

Json generationBody(Json input, int limit) => {
  ...input,
  'store': false,
  'service_tier': 'default',
  'max_output_tokens': limit,
};

ModelDraft parseOpenAiDraft(Json response) {
  if (response['status'] != 'completed' ||
      response['error'] != null ||
      response['incomplete_details'] != null ||
      response['store'] != false ||
      response['reasoning']?['effort'] != 'high' ||
      response['tools'] is! List ||
      response['tools'].isNotEmpty) {
    throw const Denied('incomplete');
  }
  ModelDraft? draft;
  for (final item in response['output'] as List) {
    if (item['type'] == 'reasoning') continue;
    if (item['type'] != 'message' ||
        item['role'] != 'assistant' ||
        item['status'] != 'completed' ||
        draft != null) {
      throw const Denied('item');
    }
    final part = (item['content'] as List).single;
    if (part['type'] != 'output_text') throw const Denied('refusal');
    draft = draftSchema.parse(jsonDecode(part['text']));
  }
  if (draft == null) throw const Denied('empty');
  return draft;
}

// A calendar hint never authorizes a call or chooses a fallback provider.
String deepSeekTimeBand(DateTime now, {required bool? holiday}) {
  final bj = now.toUtc().add(const Duration(hours: 8));
  if (bj.weekday > 5 ||
      holiday == true ||
      !(bj.hour >= 9 && bj.hour < 12 || bj.hour >= 14 && bj.hour < 18)) {
    return 'offPeak';
  }
  return holiday == null ? 'checkHoliday' : 'peak';
}
