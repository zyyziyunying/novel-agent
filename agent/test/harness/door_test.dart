import 'dart:math';
import 'package:novel_agent/src/harness/harness.dart';
import 'package:test/test.dart';
import 'door.dart';

void main() {
  test('一次缩句，无查询或总结，按 UTF-16 原位拼接', () async {
    final h = scene(instruction: '只缩句');
    expect((await h.start())['preview'], '🌙夜深。门响了。阿澄屏住呼吸。');
    expect(h.trace.map((e) => e['kind']), [
      'accepted',
      'decide',
      'review',
      'end',
    ]);
  });
  test('同一首轮输入，随机引用和引文仅来自真实工具观察', () async {
    final inputs = [];
    for (final quote in [unique, shared, null]) {
      final ref = 'e-${Random.secure().nextInt(1 << 30)}';
      final h = scene(quote: quote, ref: ref, id: '未知题名-$ref');
      final result = await h.start();
      final calls = h.trace.where((e) => e['kind'] == 'decide').toList();
      expect(calls, hasLength(quote == shared ? 3 : 2));
      inputs.add(calls.first['input']);
      final observation = calls[1]['input']['history'].single['observation'];
      if (quote == null) {
        expect(result['kind'], 'ask');
        expect(observation.containsKey('gap'), isTrue);
      } else {
        expect(observation['matches'].single['quote'], quote);
        expect(observation['matches'].single['ref'], ref);
        expect(result['refs'], quote == unique ? [ref] : [ref, '$ref-2']);
        if (quote == shared) {
          expect(
            calls.last['input']['history'].last['decision']['name'],
            'search',
          );
        }
        expect(result['text'], contains(quote == unique ? '泄露' : '保留'));
      }
    }
    expect(inputs[0], inputs[1]);
    expect(inputs[0], inputs[2]);
  });
  for (final boundary in ['request', 'observed', 'review']) {
    for (final reason in ['cancelled', 'targetChanged', 'revoked']) {
      test('$boundary / $reason 优先于交付', () async {
        late Harness h;
        h = scene(
          onEvent: (kind) {
            if (kind != boundary) return;
            switch (reason) {
              case 'cancelled':
                h.stop();
              case 'targetChanged':
                h.correct(8);
              case 'revoked':
                h.revoke(2);
            }
          },
        );
        expect((await h.start())['reason'], reason);
        expect(
          h.trace
              .skipWhile((e) => e['kind'] != 'invalidated')
              .map((e) => e['kind']),
          ['invalidated', 'end'],
        );
      });
    }
  }
}
