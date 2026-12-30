// All input is a fresh, authorized Harness projection. There is no stored
// conversation to append to, even on rollback or when a reader is replaced.
import 'dart:convert';

import 'package:novel_contracts/novel_contracts.dart';

enum ContextLayout { snapshot, events }

const eventTemplate = 'openai-context-events-1';

Json _user(Json data) => {
  'role': 'user',
  'content': jsonEncode(sortedJson(data)),
};

/// Split only data messages. A view cannot supply its own role, invoke a
/// provider tool or promote text from an observation to a system instruction.
List<Json> contextMessages(Json projection, ContextLayout layout) {
  if (layout == ContextLayout.snapshot) {
    return [
      {'role': 'user', 'content': jsonEncode(projection)},
    ];
  }
  final task = Map.of(projection);
  final history = task.remove('history') as List;
  final remaining = task.remove('remaining') as Json;
  return [
    _user({'task': task}),
    for (final (i, entry) in history.indexed)
      _user({'event': i, 'data': entry as Json}),
    _user({'remaining': remaining}),
  ];
}

/// Local fixture decoder only. Check frame indices and roles here. The
/// mock driver also compares the entire result with the authorized projection.
Json simulationProjection(Json request) {
  final messages = request['input'] as List;
  if (messages.length < 2 || messages.first['role'] != 'system') {
    throw const FormatException('缺少系统或任务消息');
  }
  Json data(int i) {
    final msg = object(messages[i], {'role', 'content'});
    if (msg['role'] != 'user') throw const FormatException('数据消息越权');
    return jsonDecode(msg['content']) as Json;
  }

  final first = data(1);
  if (messages.length == 2) {
    if (first['history'] is! List || first['remaining'] is! Json) {
      throw const FormatException('无效快照');
    }
    return first;
  }
  final task = object(first, {'task'})['task'] as Json;
  if (task.containsKey('history') || task.containsKey('remaining')) {
    throw const FormatException('固定任务夹带动态数据');
  }
  final events = <Json>[];
  for (var i = 2; i < messages.length - 1; i++) {
    final frame = object(data(i), {'event', 'data'});
    if (frame['event'] is! int || frame['event'] != events.length) {
      throw const FormatException('事件次序不连续');
    }
    events.add(frame['data'] as Json);
  }
  final budget = object(data(messages.length - 1), {'remaining'});
  return {...task, 'history': events, 'remaining': budget['remaining'] as Json};
}
