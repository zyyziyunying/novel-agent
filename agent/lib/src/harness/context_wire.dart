// H7 offline only. Keep L1's frozen five-decision contract unchanged.
import 'dart:convert';

import 'package:novel_contracts/novel_contracts.dart';

import '../openai_context.dart';
import '../openai_decision.dart';
import '../openai_responses.dart';
import 'protocol.dart';

enum Breakpoints { firstThree, spaced }

const _explicit = {'mode': 'explicit'};

bool completeGroup(Json event) =>
    event['decision'] != null && event['observation'] != null;

List<int> _positions(Json view, Breakpoints policy, bool child) {
  if (child) return [];
  final result = [1]; // Message zero is the system instruction.
  var group = 0;
  for (final (i, data) in (view['history'] as List).indexed) {
    if (policy == Breakpoints.firstThree ||
        completeGroup(data) && const {1, 3, 7}.contains(++group)) {
      result.add(i + 2);
      if (result.length == 4) break;
    }
  }
  return result;
}

/// This pair is serialized and inspected locally, never dispatched.
final class ContextWire {
  ContextWire._(this.count, this.generation, this.marks, this.plain);

  factory ContextWire.build(
    Json view,
    Breakpoints policy, {
    required bool child,
  }) {
    final plain = decisionInput(
      OpenAiWriter.sol,
      view,
      child: child,
      layout: ContextLayout.events,
    );
    final messages = List<Json>.from(plain['input']);
    final marks = _positions(view, policy, child);
    for (final i in marks) {
      final original = messages[i];
      messages[i] = {
        'role': 'user',
        'content': [
          {
            'type': 'input_text',
            'text': original['content'],
            'prompt_cache_breakpoint': _explicit,
          },
        ],
      };
    }
    final count = {...plain, 'input': messages};
    return ContextWire._(
      count,
      {...generationBody(count, 2048), 'prompt_cache_options': _explicit},
      marks,
      plain,
    );
  }

  final Json count, generation, plain;
  final List<int> marks;
  late final String encoded = jsonEncode(generation);
  late final List<int> bytes = utf8.encode(encoded);
  int get units => encoded.length;

  // Exclude the dynamic balance and the closing bracket. A following comma
  // must occupy the same offset whether a new event arrived or not.
  List<int> prefix({bool taskOnly = false, int? through}) {
    final input = generation['input'] as List;
    final stable = input
        .take(
          taskOnly
              ? 2
              : through != null
              ? through + 1
              : input.length - 1,
        )
        .toList();
    final head = jsonEncode({'model': generation['model'], 'input': stable});
    return utf8.encode('${head.substring(0, head.length - 2)},');
  }

  /// Compare to a fresh canonical count body, not to either mutable peer.
  void verify(Json view, Breakpoints policy, {required bool child}) {
    void check(bool ok) {
      if (!ok) throw const FormatException('H7 报文或断点不一致');
    }

    final expected = decisionInput(
      OpenAiWriter.sol,
      view,
      child: child,
      layout: ContextLayout.events,
    );
    final input = List<Json>.from(count['input']);
    final found = <int>[];
    for (final (i, message) in input.indexed) {
      if (message['content'] is String) continue;
      check(i > 0 && i < input.length - 1 && message['role'] == 'user');
      object(message, {'role', 'content'});
      final parts = message['content'];
      check(parts is List && parts.length == 1);
      final part = object(parts.single, {
        'type',
        'text',
        'prompt_cache_breakpoint',
      });
      check(
        part['type'] == 'input_text' &&
            part['text'] is String &&
            jsonEncode(part['prompt_cache_breakpoint']) ==
                jsonEncode(_explicit),
      );
      found.add(i);
      input[i] = {'role': 'user', 'content': part['text']};
    }
    check(jsonEncode(found) == jsonEncode(_positions(view, policy, child)));
    final unwrapped = {...count, 'input': input};
    check(jsonEncode(unwrapped) == jsonEncode(expected));
    check(digest(simulationProjection(unwrapped)) == digest(view));
    check(
      jsonEncode(generation) ==
          jsonEncode({
            ...generationBody(count, 2048),
            'prompt_cache_options': _explicit,
          }),
    );
    check(jsonEncode(generation) == encoded);
  }
}

int sharedBytes(List<int> a, List<int> b) {
  var i = 0;
  while (i < a.length && i < b.length && a[i] == b[i]) {
    i++;
  }
  return i;
}
