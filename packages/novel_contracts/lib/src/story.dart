import 'dart:convert';

import 'memory_basis.dart';
import 'v2/validation.dart';
import 'workspace.dart';

/// A point can be scheduled before the target chapter exists. Each edition
/// owns its result indices. Links never migrate implicitly across editions.
final class ChapterPlan {
  ChapterPlan.fromJson(Object? value)
    : this._(
        objectWithOptional(
          value,
          {
            'point',
            'version',
            'title',
            'actors',
            'requires',
            'outcomes',
            'first',
            'last',
            'dependencies',
          },
          {'level', 'parent', 'order', 'turn', 'conceal'},
        ),
      );
  ChapterPlan._(Json j)
    : level = choice(
        j.containsKey('level') ? j['level'] : 'chapter',
        planLevels.keys.toSet(),
      ),
      conceal = items(j.containsKey('conceal') ? j['conceal'] : [], identifier),
      parent = optionalIdentifier(j['parent']),
      order = integer(j.containsKey('order') ? j['order'] : 0),
      turn = readText(j.containsKey('turn') ? j['turn'] : '', allowEmpty: true),
      point = identifier(j['point']),
      version = identifier(j['version']),
      title = readText(j['title']),
      actors = items(j['actors'], identifier),
      requires = readText(j['requires'], allowEmpty: true),
      outcomes = items(j['outcomes'], identifier),
      first = integer(j['first'], minimum: 1),
      last = integer(j['last'], minimum: 1),
      dependencies = items(j['dependencies'], identifier) {
    if (parent == version ||
        level == 'book' && parent != null ||
        (level == 'scene'
            ? parent == null ||
                  first != last ||
                  order < 1 ||
                  turn.trim().isEmpty
            : order != 0 || turn.isNotEmpty)) {
      throw const FormatException('场景需要所属章节关键点、单章位置、顺序和转折，其他层级不能设置场景字段');
    }
    uniqueIds(conceal);
    uniqueIds(actors);
    uniqueIds(outcomes);
    uniqueIds(dependencies);
    if (first > last || outcomes.isEmpty || dependencies.contains(version)) {
      throw const FormatException('规划章节范围、预期结果或前置版本无效');
    }
  }
  final List<String> conceal;
  final String level, turn;
  final int order;
  final String? parent;
  bool accepts(ChapterPlan child) =>
      covers(child.first) &&
      covers(child.last) &&
      allowedParents[child.level]!.contains(level);
  final String point, version, title, requires;
  final List<String> actors, outcomes, dependencies;
  final int first, last;
  bool covers(int number) => first <= number && number <= last;
  Json toJson() => {
    if (conceal.isNotEmpty) 'conceal': conceal,
    if (level != 'chapter') 'level': level,
    'parent': ?parent,
    if (level == 'scene') ...{'order': order, 'turn': turn},
    'point': point,
    'version': version,
    'title': title,
    'actors': actors,
    'requires': requires,
    'outcomes': outcomes,
    'first': first,
    'last': last,
    'dependencies': dependencies,
  };
}

const planLevels = {
  'book': '全书目标与结局',
  'volume': '分卷目标',
  'chapter': '章节关键点',
  'scene': '场景卡',
};
const allowedParents = {
  'book': <String>{},
  'volume': {'book'},
  'chapter': {'book', 'volume'},
  'scene': {'chapter'},
};

const storyOperations = {
  'saveBlurb',
  'savePlan',
  'choosePlan',
  'archivePlan',
  'reviewPlan',
  'linkOutcome',
  'reextractMemory',
};
void validateStoryCommand(String operation, Json payload) {
  switch (operation) {
    case 'saveBlurb':
      objectWithOptional(payload, {'source', 'text'}, {'summaryProduct'});
      if (payload.containsKey('summaryProduct')) {
        identifier(payload['summaryProduct']);
      }
      identifier(payload['source']);
      readText(payload['text']);
    case 'savePlan':
      ChapterPlan.fromJson(payload);
    case 'choosePlan':
    case 'archivePlan':
      object(payload, {'version'});
      identifier(payload['version']);
    case 'reviewPlan':
      object(payload, {'version', 'node'});
      identifier(payload['version']);
      identifier(payload['node']);
    case 'linkOutcome':
      object(payload, {'version', 'outcome', 'node', 'event', 'linked'});
      identifier(payload['version']);
      identifier(payload['node']);
      integer(payload['event']);
      integer(payload['outcome']);
      if (payload['linked'] is! bool) throw const FormatException('是否关联需要布尔值');
    case 'reextractMemory':
      object(payload, {'number'});
      integer(payload['number'], minimum: 1);
    default:
      throw const FormatException('未知剧情操作');
  }
}

/// One observed change. Observer separates objective facts and beliefs.
/// A tombstone closes an interval without deleting the earlier observation.
final class Occurrence {
  Occurrence.fromJson(Object? value)
    : this._(
        object(value, {
          'subject',
          'property',
          'observer',
          'value',
          'operation',
          'actors',
          'evidence',
          'dependencies',
        }),
      );
  Occurrence._(Json j)
    : subject = identifier(j['subject']),
      property = identifier(j['property']),
      observer = optionalIdentifier(j['observer']),
      value = readText(j['value']),
      operation = choice(j['operation'], {'set', 'remove'}),
      actors = items(j['actors'], identifier),
      evidence = ChapterEvidence.fromJson(j['evidence']),
      dependencies = items(j['dependencies'], identifier) {
    uniqueIds(actors);
    uniqueIds(dependencies);
    readText(evidence.text);
  }
  final String subject, property, value, operation;
  final String? observer;
  final ChapterEvidence evidence;
  final List<String> actors, dependencies;
  // A person may hold several items. The inverse property 持有者 still
  // describes a single item's current owner, just as 位置 is single-valued.
  String get key =>
      jsonEncode([subject, property, observer, if (property == '持有物') value]);
  Json toJson() => {
    'subject': subject,
    'property': property,
    'observer': observer,
    'value': value,
    'operation': operation,
    'actors': actors,
    'evidence': evidence.toJson(),
    'dependencies': dependencies,
  };
}

final class ChapterNode {
  ChapterNode({
    required this.number,
    required this.basis,
    required List<Occurrence> events,
  }) : events = List.unmodifiable(events) {
    integer(number, minimum: 1);
    if (jsonEncode(basis.evidence.map((e) => e.toJson()).toList()) !=
            jsonEncode(events.map((e) => e.evidence.toJson()).toList()) ||
        events.any((e) => !e.dependencies.every(basis.dependencies.contains))) {
      throw const FormatException('事件与节点依据不一致');
    }
    for (var i = 1; i < events.length; i++) {
      if (events[i].evidence.start < events[i - 1].evidence.start) {
        throw const FormatException('事件未按原文顺序排列');
      }
    }
  }
  final int number;
  final MemoryNodeBasis basis;
  final List<Occurrence> events;
  factory ChapterNode.fromJson(Object? value) {
    final j = object(value, {'number', 'basis', 'events'});
    return ChapterNode(
      number: integer(j['number']),
      basis: MemoryNodeBasis.fromJson(j['basis']),
      events: items(j['events'], Occurrence.fromJson),
    );
  }
  Json toJson() => {
    'number': number,
    'basis': basis.toJson(),
    'events': events.map((e) => e.toJson()).toList(),
  };
  void apply(Json state) {
    for (final (i, e) in events.indexed) {
      if (e.operation == 'remove') {
        state.remove(e.key);
      } else {
        state[e.key] = {
          ...e.toJson(),
          'number': number,
          'chapterId': basis.chapterId,
          'versionId': basis.versionId,
          'node': basis.id,
          'event': i,
        };
      }
    }
  }
}
