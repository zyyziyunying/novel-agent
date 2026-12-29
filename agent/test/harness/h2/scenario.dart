import 'package:novel_agent/src/harness/harness.dart';
import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_agent/src/harness/materials.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_agent/src/harness/skills.dart';
import 'package:novel_agent/src/model.dart' show OfflineDecisionModel;
import 'package:novel_contracts/novel_contracts.dart';
import '../door.dart';

Json call(String name, String key, Json fields) => {
  'kind': 'delegate',
  'name': name,
  'args': {'key': key, ...fields},
};
Json spawn(
  String key, {
  bool blind = false,
  String question = '哪一处动静最易泄露身份？',
  String? preset,
  List<String> refs = const [],
  String output = 'observation',
}) => call('spawn', key, {
  'mode': blind ? 'fresh' : 'scoped',
  'question': question,
  'purpose': '决定是否保留节奏',
  'deliverable': output,
  'until': 8,
  'stop': '找到直接依据或说明缺口',
  'refs': refs,
  'preset': preset,
});
Json waitFor(String run) => call('wait', 'wait-$run', {'run': run});
Json follow(String run, String question) =>
    call('followup', 'more-$run', {'run': run, 'question': question});
Json cancel(String run) => call('cancel', 'cancel-$run', {'run': run});
List<Json> observed(Json input, String name) => [
  for (final e in input['history'])
    if (e['decision']?['name'] == name) e['observation'] as Json,
];

ReadingRoom roomFor(
  String quote, {
  String hidden = 'SECRET',
  bool Function()? current,
}) => ReadingRoom('book', 8, [
  Passage(
    work: 'book',
    chapter: 9,
    version: 'later-$hidden',
    start: 0,
    end: hidden.length,
    readerVisible: true,
    transferable: true,
    load: () => hidden,
  ),
  Passage(
    work: 'book',
    chapter: 4,
    version: 'v4',
    start: 0,
    end: quote.length,
    readerVisible: true,
    transferable: true,
    current: current,
    load: () => quote,
  ),
  Passage(
    work: 'book',
    chapter: 5,
    version: 'plan-$hidden',
    start: 0,
    end: hidden.length,
    load: () => hidden,
  ),
  Passage(
    work: 'book',
    chapter: 7,
    version: 'error-$hidden',
    start: 0,
    end: hidden.length,
    hidden: true,
    load: () => throw Exception(hidden),
  ),
]);

Future<Json> reader(Json input) async {
  if (observed(input, 'read').isEmpty) {
    return tool('read', input['catalog'].first);
  }
  final evidence = observed(input, 'read').single['matches'].single;
  return say('answer', '先注意到敲门的节奏。', [evidence['ref']]);
}

Delegation teamFor(
  Decide decide, {
  String quote = unique,
  String hidden = 'SECRET',
  DriverFactory? driver,
  Limits limits = const Limits(),
  bool allowed = true,
  bool draft = false,
  int requiredReaders = 0,
  OfflineDecisionModel? parentModel,
  ReadingRoom? room,
  int permission = 1,
  Iterable<Method>? skills,
  Iterable<Tool> transfer = Tool.values,
  void Function(String)? onEvent,
}) {
  final h = scene(
    decide: decide,
    permission: permission,
    room: room ?? roomFor(quote, hidden: hidden),
    model: parentModel,
    steps: 20,
    tools: 16,
    skills: skills,
    onEvent: onEvent,
  );
  final db = RunLedger.create(
    scope: Delegation.scopeOf(h),
    now: h.now,
    limits: limits,
  );
  return Delegation(
    leader: h,
    ledger: db,
    shareMethods: skills,
    allowed: allowed,
    allowDraft: draft,
    requiredReaders: requiredReaders,
    transferable: transfer,
    driver: driver ?? (_, _) => (script: reader, model: null),
  );
}

/// Choose by evidence only. Neither the host nor the child gets this policy.
Future<Json> lead(Json input) async {
  final readings = observed(input, 'read');
  if (readings.isEmpty) return tool('read', input['catalog'].first);
  final evidence = readings.single['matches'].single;
  if (!evidence['quote'].contains('只有')) {
    return say('answer', '节奏并不独有。', [evidence['ref']]);
  }
  final jobs = observed(input, 'spawn');
  if (jobs.isEmpty) {
    return spawn(
      'first',
      blind: true,
      question: '“${evidence['quote']}”是否指向哥哥？',
      refs: [evidence['ref']],
    );
  }
  final reports = observed(input, 'wait');
  if (reports.isEmpty) return waitFor(jobs.single['run']);
  final report = reports.single['report'];
  if (report == null) return say('ask', '缺少独立意见。');
  if (report['text'] == '有分歧') return say('ask', '由作者决定是否揭示。');
  if (report['text'] == '不确定' && observed(input, 'search').isEmpty) {
    return tool('search', {'query': '脚步'});
  }
  return say('answer', '保留写法。', [report['evidence'].first['ref']]);
}

Future<Json> pair(Json input) async {
  final jobs = observed(input, 'spawn');
  if (jobs.length < 2) return spawn('reader-${jobs.length}', blind: true);
  final reports = observed(input, 'wait');
  for (final job in jobs) {
    if (!reports.any((r) => r['run'] == job['run'])) return waitFor(job['run']);
  }
  return say('answer', '已核对两份独立意见。');
}
