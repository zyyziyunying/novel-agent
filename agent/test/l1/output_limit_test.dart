import 'dart:convert';
import 'dart:io';

import 'package:novel_agent/src/harness/author_fixture.dart';
import 'package:novel_agent/src/harness/ledger.dart' show Denied;
import 'package:test/test.dart';

import '../../tool/openai_l1.dart' as l1;

const marker = 'PARTIAL_OR_UNTRUSTED_PROVIDER_TEXT';
void main() {
  late Directory dir;
  setUp(
    () => dir = (Directory(
      '.local',
    )..createSync()).createTempSync('l1-output-test-').absolute,
  );
  tearDown(() {
    for (final f in dir.listSync().whereType<File>()) {
      final s = f.readAsStringSync();
      for (final forbidden in [
        marker,
        'fixture-only-l1',
        'PRIVATE_REASONING_MARKER',
        '小雨靴',
        '候车室',
      ]) {
        expect(s, isNot(contains(forbidden)));
      }
    }
  });
  // Exercise the observed numeric boundary without reusing a private prompt,
  // model text, request identifier, or an old authorization.
  for (final (reason, status, output, expected) in [
    ('max_output_tokens', 'incomplete', 768, 'maxOutputTokens'),
    ('max_output_tokens', 'incomplete', 2048, 'maxOutputTokens'),
    ('content_filter', 'incomplete', 768, 'contentFilter'),
    (marker, 'incomplete', 768, 'incomplete'),
    (null, 'incomplete', 768, 'incomplete'),
    (null, 'incomplete', 2048, 'incomplete'),
    (null, 'failed', 768, 'responseStatus'),
    ('max_output_tokens', 'completed', 768, 'unexpectedDetails'),
    (null, 'completed', 768, 'storage'),
    (null, 'completed', 769, 'effort'),
    (null, 'completed', 770, 'providerTools'),
    (null, 'completed', 771, 'providerError'),
    (null, 'completed', 2049, 'usage'),
  ]) {
    test('隔离状态 $status / $reason / $output ：$expected', () async {
      var calls = 0;
      final r = await l1.rehearsePair(
        dir,
        reply: (count, body, n) async {
          calls++;
          final raw = await l1.simulate(count, body, n);
          if (count) {
            raw['input_tokens'] = 2543;
            return raw;
          }
          expect(body['max_output_tokens'], 2048);
          raw['status'] = status;
          if (reason != null) {
            raw['incomplete_details'] = {'reason': reason, 'message': marker};
          }
          raw['usage'] = {
            'input_tokens': 2543,
            'output_tokens': output,
            'total_tokens': 2543 + output,
            'input_tokens_details': {
              'cached_tokens': 0,
              'cache_write_tokens': 2540,
            },
            'output_tokens_details': {'reasoning_tokens': 212},
          };
          raw['output'].last['content'].first['text'] = marker;
          if (expected == 'storage') raw['store'] = true;
          if (expected == 'effort') raw['reasoning']['effort'] = 'low';
          if (expected == 'providerTools') raw['tools'] = [marker];
          if (expected == 'providerError') raw['error'] = {'message': marker};
          return raw;
        },
      );
      expect(calls, 2);
      expect(r['complete'], false);
      expect(r['stopped'], expected);
      expect(r['outcomes'], hasLength(1));
      final attempt = r['attempts'].last;
      expect(attempt.containsKey('decision'), false);
      expect(attempt['completion']['status'], status);
      expect(
        attempt['completion']['reason'],
        reason == marker ? 'unknown' : reason ?? 'absent',
      );
      expect(
        attempt['completion']['errorPresent'],
        expected == 'providerError',
      );
      if (output <= 2048) {
        expect(attempt['atOutputLimit'], output == 2048);
        expect(r['heldMicroUsd'], 0);
        expect(r['knownMicroUsd'], 6356 + output * 10);
      } else {
        expect(r['heldMicroUsd'], 30720);
        expect(r['knownMicroUsd'], 0);
      }
      expect(l1.inspectPairMock(dir), r);
      expect(() => l1.pairReview(r), throwsA(isA<Denied>()));
      await expectLater(l1.rehearsePair(dir), throwsA(isA<Denied>()));
    });
  }
  for (final output in [768, 1024, 2048]) {
    test('完整合法的回答 $output tokens 不因旧上限或恰好用满而误判', () async {
      final r = await l1.rehearsePair(
        dir,
        reply: (count, body, n) async {
          final raw = await l1.simulate(
            count,
            body,
            n,
            (j) async => {'kind': 'answer', 'text': '仅代表个人。', 'refs': []},
          );
          if (!count) {
            raw['usage']['output_tokens'] = output;
            raw['usage']['total_tokens'] = 600 + output;
          }
          return raw;
        },
      );
      expect(r['complete'], true);
      expect(r['attempts'].last['atOutputLimit'], output == 2048);
      expect(r['knownMicroUsd'], 2 * (1200 + 10 * output));
      expect(l1.inspectPairMock(dir), r);
    });
  }
  test('并发父子分别计量，主创最终回复截断不得开始下一组', () async {
    final r = await l1.rehearsePair(
      dir,
      reply: (count, body, n) async {
        final raw = await l1.simulate(count, body, n);
        if (!count) {
          final j = jsonDecode(body['input'].last['content']);
          if (j.containsKey('collaboration') &&
              j['history']
                      .where((e) => e['observation']['report'] != null)
                      .length ==
                  2) {
            raw['status'] = 'incomplete';
            raw['incomplete_details'] = {'reason': 'max_output_tokens'};
            raw['usage']['output_tokens'] = 2048;
            raw['usage']['total_tokens'] = 2648;
            raw['output'].last['content'].first['text'] = marker;
          }
        }
        return raw;
      },
    );
    expect(r['stopped'], 'maxOutputTokens');
    expect(r['generations'], 9);
    expect(r['counts'], 9);
    expect(r['knownMicroUsd'], 8 * 2200 + 21680);
    expect(r['attempts'].every((a) => a['root'] == 'D/pair/sol'), true);
    expect(r['attempts'].last['atOutputLimit'], true);
    expect(r['outcomes'].first['kind'], isNot('answer'));
  });
  for (final fault in ['none', 'foreignRef', 'foreignRun']) {
    test('只允许公开的短编号，恢复来源且不改自由文本 $fault', () async {
      var checked = false;
      final r = await l1.rehearsePair(
        dir,
        fixture: (j) async {
          final d = await authorFixture(j);
          if (!j.containsKey('collaboration')) return d;
          expect(jsonEncode(j), isNot(matches(RegExp('[0-9a-f]{64}/[ds]'))));
          if (d['kind'] == 'answer') {
            checked = true;
            expect(d['uses'].map((u) => u['run']), ['r1', 'r2']);
            final refs = [
              for (final h in j['history'])
                if (h['observation']['report'] != null)
                  h['observation']['report']['evidence'].single['ref'],
            ];
            expect(refs, ['r1/e1', 'r2/e1']);
            d['text'] = '保留字面 r1，不重写。';
            d['refs'] = fault == 'foreignRef' ? ['r1/e99'] : refs;
            if (fault == 'foreignRun') d['uses'].first['run'] = 'r9';
          }
          return d;
        },
      );
      expect(checked, true);
      if (fault != 'none') {
        expect(
          r['stopped'],
          fault == 'foreignRef' ? 'invalidCitation' : 'unknownRun',
        );
        expect(r['complete'], false);
        return;
      }
      expect(r['complete'], true);
      final a = r['outcomes'].first;
      expect(a['text'], '保留字面 r1，不重写。');
      expect(a['refs'], a['consumed'].map((v) => '$v/e1'));
      expect(a['uses'].map((u) => u['run']), a['consumed']);
      expect(r['assessment']['bothDispositions'], true);
    });
  }
}
