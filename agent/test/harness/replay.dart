import 'dart:convert';
import 'package:novel_agent/src/harness/harness.dart';
import 'package:novel_agent/src/harness/skills.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'door.dart';

/// No disk access. The test reads the independently retained transcript.
/// Fixed references here complement the unpredictable ones in door_test.
Future<List<Json>> replay() async {
  final rows = <Json>[];
  late Harness cancelled;
  cancelled = scene(
    id: 'stop',
    onEvent: (event) {
      if (event == 'observed') cancelled.stop();
    },
  );
  final scenarios = [
    scene(id: 'direct', instruction: '只缩句'),
    scene(id: 'unique'),
    scene(id: 'shared', quote: shared),
    scene(id: 'gap', quote: null),
    cancelled,
    scene(id: 'named', namedSkill: methods.first.id),
    scene(
      id: 'chosen',
      decide: (input) async {
        if (input['history'].isEmpty) return tool('skill', methods.last.pin);
        return doorPolicy(input);
      },
    ),
  ];
  for (final session in scenarios) {
    final result = await session.start();
    final events = session.trace;
    final receipt = await session.start();
    rows.add({
      'scenario': session.id,
      'result': result,
      'events': events,
      'decisions': events.where((e) => e['kind'] == 'decide').length,
      'tools': events.where((e) => e['kind'] == 'observed').length,
      'attempts': events.where((e) => e['kind'] == 'usage').length,
      'replayEqual': jsonEncode(receipt) == jsonEncode(result),
      'extraEventsOnReplay': session.trace.length - events.length,
    });
  }
  return rows;
}

Future<void> main() async {
  for (final row in await replay()) {
    print(jsonEncode(row));
  }
}
