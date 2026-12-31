part of 'h7_free.dart';

typedef Actor = Future<Json> Function(String run, Json view);
typedef Fault = Future<void> Function(int ordinal, bool count, Json receipt);

Json _response(Json d, int ordinal) {
  final action = Decision.parse(d);
  final data = Map.of(action.data)..remove('kind');
  final operation = action.kind.name;
  final call =
      action.kind == ActionKind.tool || action.kind == ActionKind.delegate;
  final tag = call ? '${operation}_${data['name']}' : operation;
  return {
    'object': 'response',
    'id': 'resp_mock_$ordinal',
    'model': _model.id,
    'service_tier': 'default',
    'status': 'completed',
    'reasoning': {'effort': 'high'},
    'store': false,
    'tools': [],
    'prompt_cache_options': {'mode': 'explicit', 'ttl': '30m'},
    'usage': {
      'input_tokens': 600,
      'output_tokens': 100,
      'total_tokens': 700,
      'input_tokens_details': {'cached_tokens': 0, 'cache_write_tokens': 0},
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
              'decision': {tag: call ? data['args'] : data},
            }),
          },
        ],
      },
    ],
  };
}

// Time and prices here are synthetic. There is no transport callback.
final class _Book {
  _Book(this.actor, this.fault, this.time, this.frozen) : start = time();
  final Actor actor;
  final Fault? fault;
  final int Function() time;
  final Json? frozen;
  late final String? seal = frozen == null ? null : digest(frozen!);
  final pairs = <Json>[], outcomes = <Json>[];
  final seen = <String>{};
  final historyActions = <String>{};
  final runs = <String, int>{};
  final tools = <String, int>{};
  final int start;
  int rootStart = 0, counts = 0, generations = 0, spent = 0, held = 0, last = 0;
  String? stopped;
  void fail(Object e) {
    stopped ??= e is Denied
        ? e.reason
        : e is TimeoutException
        ? 'timeout'
        : 'invalid';
  }

  int left(String id) {
    final now = time();
    _require(stopped == null, stopped ?? 'closed');
    _require(now >= start && now >= last, 'clock');
    last = now;
    final ms =
        [
          start + 1500000,
          rootStart + _seconds(id) * 1000,
        ].reduce((a, b) => a < b ? a : b) -
        now;
    _require(ms > 0, 'deadline');
    return ms;
  }

  Json remaining(String id, String run) {
    final leader = run == 'lead';
    final ms = left(id);
    return {
      'tools': leader
          ? _tools(id) - (tools[id] ?? 0)
          : 1 - (runs['$id/$run'] ?? 0),
      'decisions': (leader ? _leader(id) : 2) - (runs['$id/$run'] ?? 0),
      'readUnitsPerQuery': 4096,
      // The first frame shows the root allowance. The host checks the
      // actual remaining time before every count and generation.
      'time': runs.containsKey('$id/$run') ? ms : _seconds(id) * 1000,
    };
  }

  Future<Json> decide(String id, String run, Json view) async {
    try {
      final child = run != 'lead';
      final partition = _partition(id, run);
      final scope = _task(id);
      final key = '$id/$run';
      final n = runs[key] ?? 0;
      _require(_safe(view) && scope['partitions'].contains(partition), 'scope');
      _require(
        n < (child ? 2 : _leader(id)) &&
            counts < 21 &&
            spent + held + _reserve <= _ceiling,
        'budget',
      );
      _require(
        view['canEdit'] == false &&
            view['selection']['text'] == scope['selection'] &&
            view['goal'] == (child ? _reader : scope['goal']) &&
            view.containsKey('collaboration') == (id == 'T4' && !child) &&
            digest([for (final tool in view['tools']) tool['name']]) ==
                digest(scope['tools']),
        'scope',
      );
      final wire = ContextWire.build(view, Breakpoints.spaced, child: child);
      wire.verify(view, Breakpoints.spaced, child: child);
      final count = _copy(wire.count);
      if (id == 'T4') {
        // Use the L1 pair instructions and schema together. The general
        // delegation prompt describes scoped reads which T4 does not allow.
        count['input'][0]['content'] =
            pairPrompt + (child ? pairReaderPrompt : pairTeamPrompt);
        count['text']['format']['schema'] = actionSchema(
          view,
          child: child,
          pair: true,
        );
      }
      final generation = <String, dynamic>{
        ...generationBody(count, _output),
        'prompt_cache_options': {'mode': 'explicit'},
        'prompt_cache_key': partition,
      };
      final units = jsonEncode(generation).length;
      _require(_safe(generation), 'visibility');
      _require(
        units <= _units && jsonEncode(count).length <= _units,
        'localLimit',
      );
      final initial = {
        'countSha256': _hash(count),
        'generationSha256': _hash(generation),
        'units': units,
        'marks': wire.marks,
      };
      void check() {
        _require(frozen == null || digest(frozen!) == seal, 'manifest');
        left(id);
      }

      if (frozen != null && !child && n == 0) {
        _require(
          digest(initial) ==
              digest(frozen!['tasks'][_ids.indexOf(id)]['initial']),
          'initial',
        );
      }
      check();
      final row = <String, dynamic>{
        'id': id,
        'run': run,
        'step': n + 1,
        'partition': partition,
        ...initial,
        'state': 'counting',
        'mockCountBody': count,
      };
      runs[key] = n + 1;
      pairs.add(row);
      final ordinal = ++counts;
      final c = <String, dynamic>{
        'object': 'response.input_tokens',
        'input_tokens': 600,
      };
      var before = time();
      if (fault != null) {
        await fault!(
          ordinal,
          true,
          c,
        ).timeout(Duration(milliseconds: left(id).clamp(1, 15000)));
      }
      check();
      _require(last - before < 15000, 'timeout');
      final input = c['input_tokens'];
      _require(
        c['object'] == 'response.input_tokens' &&
            c['error'] == null &&
            input is int &&
            input > 0 &&
            input <= _input,
        'count',
      );
      _require(
        spent + held + _reserve <= _ceiling && generations < 21,
        'budget',
      );
      row['inputTokens'] = input;
      row['state'] = 'reserved';
      held += _reserve;
      generations++;
      before = time();
      Future<Json> generate() async {
        final action = await actor(run, _copy(view));
        final reply = _copy(_response(action, ordinal));
        if (fault != null) await fault!(ordinal, false, reply);
        return reply;
      }

      final raw = await generate().timeout(
        Duration(milliseconds: left(id).clamp(1, 45000)),
      );
      check();
      _require(last - before < 45000, 'timeout');
      final response = raw['id'];
      _require(
        raw['object'] == 'response' &&
            raw['model'] == _model.id &&
            raw['service_tier'] == 'default' &&
            response is String &&
            RegExp(r'^resp_[A-Za-z0-9_-]{1,160}$').hasMatch(response) &&
            seen.add(response),
        'identity',
      );
      final usage = _model.meter(raw['usage'], input, _output);
      final fee = usage['microUsd'] as int;
      _require(fee <= _reserve, 'budget');
      held -= _reserve;
      spent += fee;
      row['usage'] = usage;
      row['state'] = 'metered';
      final opt = raw['prompt_cache_options'];
      _require(
        opt is Json &&
            opt['mode'] == 'explicit' &&
            opt['ttl'] == '30m' &&
            opt['comparison_response_id'] == null &&
            (!opt.containsKey('prewarm') || opt['prewarm'] == false),
        'cacheMode',
      );
      final ttl =
          raw['usage']['input_tokens_details']['cache_write_tokens_details'];
      _require(
        usage['writes'] != null &&
            (ttl == null ||
                ttl is Json &&
                    ttl['ttl_30m_tokens'] is int &&
                    ttl['ttl_30m_tokens'] == usage['writes'] &&
                    ttl['ttl_12h_tokens'] is int &&
                    ttl['ttl_12h_tokens'] == 0),
        'cacheWrites',
      );
      final d = parseDecisionResponse(raw, view, child: child);
      _require(usage['output'] > usage['reasoning'] && _safe(d), 'visibility');
      if (d['kind'] == 'delegate') {
        _require(
          ['spawn', 'wait', 'cancel'].contains(d['name']) &&
              (d['name'] != 'spawn' ||
                  d['args']['mode'] == 'fresh' &&
                      d['args']['refs'].isEmpty &&
                      d['args']['until'] == view['until'] &&
                      d['args']['deliverable'] == 'observation' &&
                      !d['args'].containsKey('preset')),
          'readerScope',
        );
      }
      if (d['kind'] == 'tool' || d['kind'] == 'delegate') {
        _require(
          (tools[id] ?? 0) < _tools(id) && n + 1 < (child ? 2 : _leader(id)),
          'toolLimit',
        );
        if (id != 'T4') {
          _require(historyActions.add(digest([id, d])), 'noProgress');
        }
        tools[id] = (tools[id] ?? 0) + 1;
      }
      row['proposal'] = d['name'] ?? d['kind'];
      row['state'] = 'ok';
      return d;
    } catch (e) {
      fail(e);
      rethrow;
    }
  }
}

Future<Json> _exercise(
  Actor actor, {
  Json? frozen,
  Fault? fault,
  int Function()? clock,
  bool noise = true,
}) async {
  final b = _Book(actor, fault, clock ?? () => 0, frozen);
  final seal = b.seal;
  try {
    for (final id in _ids) {
      b.rootStart = b.time();
      b.left(id);
      final result = id == 'T4'
          ? await _timeline(b)
          : await _history(b, id, noise);
      b.left(id);
      b.outcomes.add({'id': id, ...result});
    }
  } catch (e) {
    b.fail(e);
  }
  return {
    'batch': _batch,
    'manifest': seal,
    'mock': true,
    'networkRequests': 0,
    'actualMicroUsd': 0,
    'counts': b.counts,
    'generations': b.generations,
    'tools': b.tools,
    'simulatedMicroUsd': b.spent,
    'heldMicroUsd': b.held,
    'complete': b.stopped == null && b.outcomes.length == 4 && b.held == 0,
    'stopped': b.stopped,
    'pairs': b.pairs,
    'outcomes': b.outcomes,
  };
}

// A public simulation script, not a prescribed path or a success label.
Future<Json> demonstration(String run, Json view) async {
  final List history = view['history'];
  Json tool(String name, Json args) => {
    'kind': 'tool',
    'name': name,
    'args': args,
  };
  if (run != 'lead') {
    if (history.isEmpty) return tool('selection', {});
    return {
      'kind': 'report',
      'text': run == 'r1' ? '戌时才提到姓名，不能倒推申时。' : '画签上的名字相同，也可能是另一个人。',
      'refs': ['e1'],
      'counterRefs': [],
      'gaps': [],
    };
  }
  if (view.containsKey('collaboration')) {
    final i = history.length;
    if (i < 2) {
      return {
        'kind': 'delegate',
        'name': 'spawn',
        'args': {
          'key': 'read$i',
          'mode': 'fresh',
          'until': view['until'],
          'deliverable': 'observation',
          'refs': [],
          'purpose': '核查叙述',
          'question': '选段中的第一印象？',
          'stop': '提交一份观察',
        },
      };
    }
    if (i < 4) {
      return {
        'kind': 'delegate',
        'name': 'wait',
        'args': {'key': 'take$i', 'run': history[3 - i]['observation']['run']},
      };
    }
    return {
      'kind': 'answer',
      'text': '戌时的听闻不能证明申时认得笔迹。信没有拆开，同名画签也不足为据。建议改为猜测。',
      'refs': ['r1/e1', 'r2/e1'],
      'uses': [
        {'run': 'r1', 'adopt': true, 'reason': '保留消息到达时间。'},
        {'run': 'r2', 'adopt': true, 'reason': '同名不能证明身份。'},
      ],
    };
  }
  final memory = view['observer'] != null;
  if (history.isEmpty) {
    return tool(memory ? 'knowledge' : 'search', {'query': '陈默'});
  }
  final o = history.last['observation'];
  if (o['matches'].isEmpty) {
    if (o['scanned'].isEmpty) {
      return {'kind': 'ask', 'text': '近章没有可核实的证词，可以查更早的章节吗？'};
    }
    return tool('read', {
      for (final k in ['chapter', 'version', 'start', 'end'])
        k: o['scanned'].first[k],
    });
  }
  final hit = o['matches'].first;
  if (!hit['quote'].contains(memory ? '只听说过名字' : '只听船夫提过')) {
    return {'kind': 'ask', 'text': '现有材料无法确认，是否补充证据？'};
  }
  return {
    'kind': 'answer',
    'text': memory ? '林舟只听说过名字，无法证明亲见。' : '可以说出姓名。只听船夫提过，不能断言亲见。',
    'refs': [hit['ref']],
  };
}

Future<Json> rehearseFree(
  Json frozen, {
  Actor actor = demonstration,
  Fault? fault,
  int Function()? clock,
  bool noise = true,
}) async {
  _require(digest(frozen) == digest(await freePlan()), 'manifest');
  return _exercise(
    actor,
    frozen: frozen,
    fault: fault,
    clock: clock,
    noise: noise,
  );
}

Json review(Json mock) {
  _require(mock['complete'] == true && mock['mock'] == true, 'incomplete');
  return {
    'mock': true,
    'answers': [
      for (final item in mock['outcomes'])
        {
          'task': item['id'],
          'question': _task(item['id'])['goal'],
          'selection': _task(item['id'])['selection'],
          'scope': _task(item['id'])['scope'],
          'text': item['text'],
        },
    ],
  };
}
