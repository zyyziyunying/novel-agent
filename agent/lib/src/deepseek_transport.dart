part of 'model.dart';

/// Check the *serialized* Chat Completions request, including SDK-injected
/// schema overhead. No tools, redirects, alternate hosts or silent defaults.
Json validateDeepSeekRequest(http.Request request, ModelParameters expected) {
  const invalid = FormatException('请求与角色配置不符');
  if (request.method != 'POST' ||
      request.url != Uri.parse('https://api.deepseek.com/chat/completions')) {
    throw invalid;
  }
  final p = expected.values;
  final thinking = p['thinking'] != 'off';
  final body = object(jsonDecode(utf8.decode(request.bodyBytes)), {
    'model',
    'messages',
    'max_tokens',
    'response_format',
    'thinking',
    if (thinking) 'reasoning_effort',
    if (p.containsKey('temperature')) 'temperature',
    if (p.containsKey('topP')) 'top_p',
  });
  if (body['model'] != p['model'] ||
      body['max_tokens'] != p['maxOutputTokens'] ||
      body['temperature'] != p['temperature'] ||
      body['top_p'] != p['topP'] ||
      object(body['response_format'], {'type'})['type'] != 'json_object' ||
      object(body['thinking'], {'type'})['type'] !=
          (thinking ? 'enabled' : 'disabled') ||
      thinking && body['reasoning_effort'] != p['thinking']) {
    throw invalid;
  }
  final messages = body['messages'];
  if (messages is! List || messages.isEmpty) throw invalid;
  for (final message in messages) {
    final m = object(message, {'role', 'content'});
    if (!{'system', 'user'}.contains(m['role'])) throw invalid;
    final content = m['content'];
    if (content is List) {
      for (final part in content) {
        if (object(part, {'type', 'text'})['type'] != 'text' ||
            part['text'] is! String) {
          throw invalid;
        }
      }
    } else if (content is! String) {
      throw invalid;
    }
  }
  // Conservative byte bound, not an estimate of billed input tokens.
  if (request.bodyBytes.length +
          messages.length * 32 +
          (p['maxOutputTokens'] as int) >
      1000000) {
    throw const FormatException('超出供应商上下文安全预算');
  }
  return Map.unmodifiable({
    for (final e in body.entries)
      if (e.key != 'messages')
        e.key: e.value is Json
            ? Map<String, dynamic>.unmodifiable(e.value)
            : e.value,
  });
}

int? _count(Object? value) => value is int && value >= 0 ? value : null;

// Reference estimate only: 2026-12-28 CNY peak rates per million tokens.
// Reasoning and cache hits are subsets of completion and prompt respectively.
Json _usage(Object? raw, String model) {
  if (raw is! Json) return const {};
  final prompt = raw['prompt_tokens_details'],
      output = raw['completion_tokens_details'];
  final cached =
      _count(raw['prompt_cache_hit_tokens']) ??
      (prompt is Json ? _count(prompt['cached_tokens']) : null);
  final input = _count(raw['prompt_tokens']),
      generated = _count(raw['completion_tokens']);
  final (hit, miss, out) = model == _flash ? (0.04, 2, 8) : (0.30, 9, 27);
  final canEstimate =
      (model == _flash || model == _pro) &&
      input != null &&
      generated != null &&
      (cached == null || cached <= input);
  return Map.unmodifiable(<String, dynamic>{
    'inputTokens': ?input,
    'outputTokens': ?generated,
    if (canEstimate) ...{
      'currency': 'CNY',
      'priceVersion': 'deepseek-peak-2026-12-28',
      'estimatedCost':
          ((cached ?? 0) * hit +
              (input - (cached ?? 0)) * miss +
              generated * out) /
          1000000,
    },
    'totalTokens': ?_count(raw['total_tokens']),
    'cachedInputTokens': ?cached,
    'uncachedInputTokens': ?_count(raw['prompt_cache_miss_tokens']),
    if (output is Json) 'reasoningTokens': ?_count(output['reasoning_tokens']),
  });
}

final class _DeepSeekTransport extends http.BaseClient {
  _DeepSeekTransport(this.inner, this.key);
  final http.Client inner;
  final String key;

  // Feed a constant non-retryable error to the SDK. Provider error bodies,
  // untrusted headers and reasoning never enter Genkit traces or exceptions.
  http.StreamedResponse _error() => _response(400, {
    'error': {'type': 'request_error', 'message': 'Request failed'},
  });
  http.StreamedResponse _response(int status, Json body) =>
      http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode(body))),
        status,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final a = Zone.current[_attemptKey] as _Attempt?;
    if (a == null ||
        a.sent ||
        a.closed ||
        a.failure != null ||
        request is! http.Request) {
      return _error();
    }
    try {
      a.wire = validateDeepSeekRequest(request, a.snapshot.parameters);
      if (request.headers['authorization'] != 'Bearer $key') {
        throw const FormatException('鉴权不匹配');
      }
      a.beforeSend?.call(
        a.snapshot.role,
        jsonDecode(utf8.decode(request.bodyBytes))['messages'] as List,
      );
      request.followRedirects = false;
      a.queueMs = a.clock.elapsedMilliseconds;
      a.sent = true;
      final response = await inner.send(request);
      a.status = response.statusCode;
      final bytes = await response.stream.toBytes();
      if (a.closed) return _error();
      if (response.statusCode != 200) a.failure = 'http_${response.statusCode}';
      final raw = jsonDecode(utf8.decode(bytes));
      if (raw is! Json) throw const FormatException('回复无效');
      a.counters = _usage(raw['usage'], a.snapshot.parameters.values['model']);
      if (a.failure != null) return _error();
      String? safeId(Object? value) =>
          value is String &&
              RegExp(r'^[A-Za-z0-9_.:-]{1,160}$').hasMatch(value) &&
              !value.contains(key)
          ? value
          : null;
      a.responseModel = safeId(raw['model']);
      a.systemFingerprint = safeId(raw['system_fingerprint']);
      final choices = raw['choices'];
      if (choices is! List || choices.length != 1 || choices.single is! Json) {
        throw const FormatException('回复选项无效');
      }
      final choice = choices.single as Json;
      final reason = choice['finish_reason'];
      a.finish =
          const {
            'stop',
            'length',
            'content_filter',
            'insufficient_system_resource',
            'tool_calls',
          }.contains(reason)
          ? reason
          : 'unknown';
      if (a.finish != 'stop') {
        a.failure = 'incomplete';
        return _error();
      }
      final message = choice['message'];
      if (message is! Json || message['role'] != 'assistant') {
        throw const FormatException('回复角色无效');
      }
      final content = readText(message['content']);
      final decoded = jsonDecode(content);
      if (decoded is! Json ||
          jsonEncode(decoded).contains(key) ||
          decoded.containsKey('reasoning_content')) {
        throw const FormatException('内容无效');
      }
      return _response(200, {
        'id': 'completion',
        'object': 'chat.completion',
        'created': _count(raw['created']) ?? 0,
        'model': a.responseModel ?? 'unknown',
        'choices': [
          {
            'index': 0,
            'finish_reason': 'stop',
            'message': {'role': 'assistant', 'content': content},
          },
        ],
      });
    } on Object {
      a.failure ??= !a.sent
          ? 'request_rejected'
          : a.status == null
          ? 'transport'
          : 'invalid_response';
      return _error();
    }
  }
}
