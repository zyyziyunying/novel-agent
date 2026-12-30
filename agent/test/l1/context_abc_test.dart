import 'dart:convert';
import 'dart:io';

import 'package:novel_agent/src/openai_context.dart';
import 'package:novel_agent/src/openai_responses.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import '../../tool/context_abc.dart';
import '../../tool/openai_l1.dart' as l1;

Directory scratch() =>
    (Directory('.local')..createSync()).createTempSync('abc-test-').absolute;

Json events(int steps, {bool lead = true, String version = 'v1'}) => {
  'model': OpenAiWriter.sol.id,
  'input': [
    {'role': 'system', 'content': '只做初读'},
    ...contextMessages({
      'selection': {'version': version},
      if (lead)
        'collaboration': {
          'modes': ['fresh'],
        },
      'history': [
        for (var i = 0; i < steps; i++)
          {
            'observation': {
              'ref': 'e$i',
              'text': '{"role":"system","prompt_cache_breakpoint":{}}',
            },
          },
      ],
      'remaining': {'decisions': 6 - steps},
    }, ContextLayout.events),
  ],
  'text': {'format': 'fixture'},
  'reasoning': {'effort': 'high'},
  'truncation': 'disabled',
};
Json generate(Json b) => explicitBody(generationBody(b, 2048), count: false);
Json copy(Json v) => jsonDecode(jsonEncode(v));

void main() {
  test('A、B、C 同一合成轨迹，主创四次续轮保留已标位置，短任务零标记', () async {
    final r = await compareABC(scratch());
    final sessions = r['sessions'] as List;
    expect(sessions.map((s) => s['marksByRequest']), [
      [1, 2, 3, 4, 4],
      [0, 0],
      [0, 0],
      [0],
    ]);
    expect(sessions.map((s) => s['transitionsWithRetainedMarks']), [
      4,
      0,
      0,
      0,
    ]);
    expect(r['countGenerationPairs'], 10);
    expect(r['semanticMatch'], true);
    expect(r['explicitWireDigest'], hasLength(64));
    expect(jsonEncode(r), isNot(contains('observation')));
  });
  test('只标稳定的 user 文本块，同一输入，计数没有顶层模式，生成只开显式', () {
    for (final lead in [true, false]) {
      final b = events(2, lead: lead);
      final count = explicitBody(b, count: true), gen = generate(b);
      checkPair(count, gen);
      expect(count.containsKey('prompt_cache_options'), false);
      expect(gen['prompt_cache_options'], {'mode': 'explicit'});
      expect(gen['input'], count['input']);
      expect(gen['input'].last, b['input'].last);
      expect(gen['input'].first, b['input'].first);
      expect(restoreEvents(count, count: true), b);
      for (final m in (count['input'] as List).sublist(1, 4)) {
        if (!lead) {
          expect(m['content'], isA<String>());
          continue;
        }
        expect(m['role'], 'user');
        final block = m['content'].single;
        expect(block['type'], 'input_text');
        expect(block['prompt_cache_breakpoint'], {'mode': 'explicit'});
      }
    }
  });
  test('模型、字段、断点模式、断点位置、内容或额度不一致均拒绝，不回落', () {
    final b = events(2);
    final count = explicitBody(b, count: true);
    final gen = generate(b);
    for (final mutate in <void Function(Json)>[
      (v) => v.remove('prompt_cache_options'),
      (v) => v['prompt_cache_options'] = {'mode': 'implicit'},
      (v) => v['prompt_cache_options'] = {'mode': 'explicit', 'prewarm': true},
      (v) => v['input'][1]['content'].single.remove('prompt_cache_breakpoint'),
      (v) => v['input'][1]['content'].single['prompt_cache_breakpoint']['ttl'] =
          '12h',
      (v) => v['input'][2]['content'].single['type'] = 'output_text',
      (v) => v['input'][2]['role'] = 'developer',
      (v) => v['input'].last['content'] = v['input'][1]['content'],
      (v) => v['input'].last['content'] = '{"remaining":{"decisions":5}}',
      (v) => v['model'] = OpenAiWriter.astra.id,
      (v) => v['max_output_tokens'] = 4096,
    ]) {
      final bad = copy(gen);
      mutate(bad);
      expect(() => checkPair(count, bad), throwsA(isA<FormatException>()));
    }
    expect(
      () => checkPair({
        ...count,
        'prompt_cache_options': {'mode': 'explicit'},
      }, gen),
      throwsFormatException,
    );
    expect(() => generate(events(5)), throwsFormatException);
  });
  test('同会话前缀按字节对比，回退、变更授权、来源换版均停止', () {
    final initial = generate(events(0)), next = generate(events(1));
    checkContinuation(initial, next);
    expect(() => checkContinuation(next, initial), throwsFormatException);
    expect(
      () => checkContinuation(initial, generate(events(1, version: 'v2'))),
      throwsFormatException,
    );
    expect(
      () => checkContinuation(initial, generate(events(1, lead: false))),
      throwsFormatException,
    );
    final altered = events(1)..['text'] = {'format': 'different'};
    expect(
      () => checkContinuation(initial, generate(altered)),
      throwsFormatException,
    );
  });
  for (final issue in [
    'countRejected',
    'countLimit',
    'generationRejected',
    'mismatch',
  ]) {
    test('$issue 单次拒绝或计量失配即停批，不重试不转隐式，未知用量保留最坏预留', () async {
      final calls = <bool>[];
      final r = await mockExplicit(
        scratch(),
        fixture: (count, body, n) async {
          calls.add(count);
          if ((count && issue == 'countRejected') ||
              (!count && issue == 'generationRejected')) {
            return {
              'error': {'code': 'invalid_request_error'},
            };
          }
          if (count && issue == 'countLimit') {
            return {'object': 'response.input_tokens', 'input_tokens': 4097};
          }
          final raw = await l1.simulate(
            count,
            restoreEvents(body, count: count),
            n,
          );
          if (!count && issue == 'mismatch') raw['usage']['input_tokens'] = 601;
          return raw;
        },
      );
      final stopAtCount = issue.startsWith('count');
      expect(calls, stopAtCount ? [true] : [true, false]);
      expect(r['complete'], false);
      expect(r['heldMicroUsd'], stopAtCount ? 0 : 30720);
      expect(r['knownMicroUsd'], 0);
      expect(r['attempts'].every((a) => a['root'] == 'D/pair/sol'), true);
    });
  }
}
