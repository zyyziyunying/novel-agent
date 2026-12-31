part of 'h7_fixed.dart';

// In-memory observations only. A test may alter a synthetic receipt, never
// choose a request body, add dispatches or replace the fixture on disk.
typedef MockReceipt = Future<void> Function(int attempt, Json receipt);

Json _fixture(bool count, int ordinal) {
  // Deterministic accounting examples, unrelated to the fixture's token size.
  const n = 600, m = 100;
  if (count) return {'object': 'response.input_tokens', 'input_tokens': n};
  final first = (ordinal - 1) % _frames == 0;
  final write = first ? 500 : 50;
  return {
    'object': 'response',
    'model': _model.id,
    'id': 'resp_mock_$ordinal',
    'service_tier': 'default',
    'store': false,
    'tools': [],
    'status': 'completed',
    'reasoning': {'effort': 'high'},
    'prompt_cache_options': {'mode': 'explicit', 'ttl': '30m'},
    'usage': {
      'input_tokens': n,
      'output_tokens': m,
      'total_tokens': n + m,
      'input_tokens_details': {
        'cached_tokens': first ? 0 : 500,
        'cache_write_tokens': write,
        'cache_write_tokens_details': {
          'ttl_30m_tokens': write,
          'ttl_12h_tokens': 0,
        },
      },
      'output_tokens_details': {'reasoning_tokens': 20},
    },
    'output': [
      {
        'type': 'message',
        'role': 'assistant',
        'status': 'completed',
        'content': [
          {
            'type': 'output_text',
            'text': jsonEncode({
              'decision': {
                'answer': {
                  'text': '只听船夫提过。',
                  'refs': ['e1'],
                },
              },
            }),
          },
        ],
      },
    ],
  };
}

void _cache(Json raw, Json usage) {
  final opt = raw['prompt_cache_options'];
  _check(
    opt is Json &&
        opt['mode'] == 'explicit' &&
        opt['ttl'] == '30m' &&
        opt['comparison_response_id'] == null &&
        (!opt.containsKey('prewarm') || opt['prewarm'] == false),
    'cacheMode',
  );
  final ttl =
      raw['usage']['input_tokens_details']['cache_write_tokens_details'];
  _check(
    usage['writes'] != null &&
        (ttl == null ||
            ttl is Json &&
                ttl['ttl_30m_tokens'] is int &&
                ttl['ttl_30m_tokens'] == usage['writes'] &&
                ttl['ttl_12h_tokens'] is int &&
                ttl['ttl_12h_tokens'] == 0),
    'cacheWrites',
  );
}

Future<Json> rehearseFixed(
  Json frozen, {
  MockReceipt? alter,
  int Function()? clockMs,
}) async {
  final frames = await _replay();
  final plan = _plan(frames);
  final seal = digest(plan);
  _check(digest(frozen) == seal, 'manifest');
  final watch = Stopwatch()..start();
  final now = clockMs ?? () => watch.elapsedMilliseconds;
  final start = now();
  var last = start;
  int left() {
    final time = now();
    _check(time >= last, 'clock');
    last = time;
    final ms = _batchSeconds * 1000 - (time - start);
    _check(ms > 0, 'deadline');
    return ms;
  }

  final rows = <Json>[], seen = <String>{};
  var counts = 0, generations = 0, spent = 0, held = 0;
  String? stopped;
  try {
    for (final frame in frames) {
      int? counted;
      for (final count in [true, false]) {
        final arm = plan['arms'][_arms.indexOf(frame.arm)];
        final expected = arm['frames'][frame.number - 1];
        _check(
          digest(frozen) == seal && digest(frame.seal) == digest(expected),
          'manifest',
        );
        _check(
          held == 0 &&
              spent + _reserve <= _ceiling &&
              generations < _calls &&
              counts == generations + (count ? 0 : 1),
          'budget',
        );
        final ms = left();
        final limit = ms.clamp(
          1,
          1000 * (count ? _countSeconds : _generateSeconds),
        );
        final before = last;
        if (count) {
          counts++;
        } else {
          held = _reserve;
          generations++;
        }
        final row = <String, dynamic>{
          'arm': frame.arm,
          'frame': frame.number,
          'kind': count ? 'count' : 'generate',
          'sha256': expected[count ? 'countSha256' : 'generationSha256'],
          'state': 'pending',
        };
        rows.add(row);
        // Use the same map types as a decoded JSON receipt.
        final Json raw = jsonDecode(jsonEncode(_fixture(count, counts)));
        if (alter != null) {
          await alter(rows.length, raw).timeout(Duration(milliseconds: limit));
        }
        left();
        _check(last - before < limit, 'timeout');
        if (count) {
          final n = raw['input_tokens'];
          _check(
            raw['object'] == 'response.input_tokens' &&
                raw['error'] == null &&
                n is int &&
                n > 0 &&
                n <= _input,
            'count',
          );
          row['inputTokens'] = counted = n;
        } else {
          final id = raw['id'];
          _check(
            raw['object'] == 'response' &&
                raw['model'] == _model.id &&
                raw['service_tier'] == 'default' &&
                id is String &&
                RegExp(r'^resp_[A-Za-z0-9_-]{1,160}$').hasMatch(id) &&
                seen.add(id),
            'identity',
          );
          final usage = _model.meter(raw['usage'], counted!, _output);
          final fee = usage['microUsd'] as int;
          _check(fee <= held, 'budget');
          row['usage'] = usage;
          held = 0;
          spent += fee;
          _cache(raw, usage);
          final decision = parseDecisionResponse(raw, frame.view, child: false);
          _check(usage['output'] > usage['reasoning'], 'noVisibleTokens');
          final refs = <String>{
            for (final event in frame.view['history'])
              for (final match in event['observation']?['matches'] ?? [])
                match['ref'],
          };
          _check(
            refs.contains('e1') && refs.containsAll(decision['refs'] ?? []),
            'citation',
          );
          row['proposal'] = decision['kind'];
        }
        _check(digest(frozen) == seal, 'manifest');
        left();
        row['state'] = 'ok';
      }
    }
  } on TimeoutException {
    stopped = 'timeout';
  } on Denied catch (e) {
    stopped = e.reason;
  } on Object {
    stopped = 'invalidReceipt';
  }
  if (rows.isNotEmpty && rows.last['state'] == 'pending') {
    rows.last['state'] = 'stopped';
  }
  return {
    'batch': _batch,
    'manifest': seal,
    'mock': true,
    'networkRequests': 0,
    'actualMicroUsd': 0,
    'counts': counts,
    'generations': generations,
    'simulatedMicroUsd': spent,
    'heldMicroUsd': held,
    'complete': stopped == null && generations == _calls && held == 0,
    'stopped': stopped,
    'attempts': rows,
  };
}
