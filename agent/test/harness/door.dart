import 'package:novel_agent/src/harness/harness.dart';
import 'package:novel_agent/src/harness/materials.dart';
import 'package:novel_agent/src/harness/skills.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_agent/src/model.dart' show OfflineDecisionModel;
import 'package:novel_contracts/novel_contracts.dart';

const unique = '两短一长，只有哥哥这么敲门。';
const shared = '两短一长，大家平时都这么敲。';
const goal = '让敲门声有些熟悉，别让读者猜到是谁。';
const original = '🌙夜深。门外响起两短一长。阿澄屏住呼吸。';
Selection passage() => Selection(
  'book',
  'chapter8',
  'v8',
  original,
  original.indexOf('门外'),
  original.indexOf('阿澄'),
);

ReadingRoom doorRoom(String? quote) => ReadingRoom('book', 8, [
  Passage(
    work: 'book',
    chapter: 4,
    version: 'v4',
    start: 2,
    end: 2 + unique.length,
    load: () => quote,
  ),
  Passage(
    work: 'book',
    chapter: 3,
    version: 'v3',
    start: 0,
    end: '他进门前总会放轻脚步。'.length,
    load: () => '他进门前总会放轻脚步。',
  ),
]);

Json tool(String name, Json args) => {
  'kind': 'tool',
  'name': name,
  'args': args,
};
Json say(String kind, String text, [List<String> refs = const []]) => {
  'kind': kind,
  'text': text,
  if (kind == 'answer' || kind == 'replace') 'refs': refs,
};

// This policy has no fixture, expected result, title or attempt number.
Future<Json> doorPolicy(Json input) async {
  if (input['goal'] == '只缩句') return say('replace', '门响了。');
  final history = (input['history'] as List)
      .where((e) => e['observation']?['matches'] != null)
      .toList();
  if (history.isEmpty) return tool('read', input['catalog'].first);
  final result = history.last['observation'];
  if (result['gap'] != null) return say('ask', '可见范围证据不足，能补充原句吗？');
  final match = result['matches'].first;
  final risk = (match['quote'] as String).contains('只有');
  if (risk) return say('answer', '这会泄露身份，建议弱化节奏。', [match['ref']]);
  if (history.last['decision']['name'] == 'read') {
    return tool('search', {'query': '脚步'});
  }
  return say('answer', '可以保留节奏，避免再叠加脚步线索。', [
    for (final item in history) item['observation']['matches'].first['ref'],
  ]);
}

Harness scene({
  String? quote = unique,
  Decide decide = doorPolicy,
  String instruction = goal,
  String id = 'door',
  String ref = 'ref-4',
  void Function(String)? onEvent,
  ReadingRoom? room,
  Iterable<Tool> allowed = Tool.values,
  Iterable<Method>? skills,
  String? namedSkill,
  OfflineDecisionModel? model,
  bool Function()? enabled,
  bool Function()? selectionCurrent,
  int permission = 1,
  int deadline = 10000,
  int steps = 8,
  int tools = 4,
  int Function()? clock,
}) => Harness(
  workspace: 'fixture',
  revision: 42,
  id: id,
  goal: instruction,
  target: 7,
  permission: permission,
  selection: passage(),
  room: room ?? doorRoom(quote),
  decide: model == null ? decide : null,
  model: model,
  allowed: allowed,
  skills: skills ?? methods,
  namedSkill: namedSkill,
  enabled: enabled,
  selectionCurrent: selectionCurrent,
  now: clock ?? () => 0,
  deadline: deadline,
  newReference: references(ref),
  onEvent: onEvent,
  maxSteps: steps,
  maxTools: tools,
);

String Function() references(String first) {
  var count = 0;
  return () => count++ == 0 ? first : '$first-$count';
}
