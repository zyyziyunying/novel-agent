import 'package:novel_contracts/novel_contracts.dart';
import 'skills.dart';

// A replaceable scenario actor for the synthetic lab only. It receives the
// actual projected JSON and has no access to a database, tools or credentials.
Future<Json> authorFixture(Json j) async {
  final String goal = j['goal'], text = j['selection']['text'];
  final List history = j['history'];
  final tools = {for (final t in j['tools']) t['name']};
  dynamic seen(String name) => history
      .where((e) => e['decision']?['name'] == name)
      .firstOrNull?['observation'];
  Json tool(String name, Json args) => {
    'kind': 'tool',
    'name': name,
    'args': args,
  };
  Json ask(String text) => {'kind': 'ask', 'text': text};
  final uses = <Json>[
    for (final item in history)
      if (item['observation']?['report'] case final Json report)
        {
          'run': item['observation']['run'],
          'adopt': false,
          'reason': report['kind'] == 'candidate'
              ? '保留独立试稿供作者比较，不合并到主稿。'
              : '初读反应不能单独证明人物身份。',
        },
  ];
  Json answer(String text, [List refs = const []]) => {
    'kind': 'answer',
    'text': text,
    'refs': refs,
    if (uses.isNotEmpty) 'uses': uses,
  };
  final reply = history.where((e) => e['author'] != null).lastOrNull?['author'];
  if (reply != null) return answer('已收到补充：$reply。将按此范围保留原文。');
  final trial = history.firstOrNull?['deliverable'] == 'draft';
  if (j['selection']['version'] == 'visible') {
    if (seen('selection') == null) return tool('selection', {});
    return answer(text.contains('两短一长') ? '先注意到敲门的节奏。' : '先注意到选段开头的动作。', [
      seen('selection')['ref'],
    ]);
  }
  final citations = <String>[];
  String? conclusion;
  if (!trial) {
    if (goal.contains('伏笔') &&
        tools.contains('skill') &&
        seen('skill') == null) {
      return tool('skill', methods.last.pin);
    }
    if (goal.contains('查证')) {
      if (!tools.contains('read') || j['catalog'].isEmpty) {
        return ask('没有可见的前章依据。能补充原句吗？');
      }
      if (seen('read') == null) return tool('read', j['catalog'].first);
      final hit = (seen('read')['matches'] as List).firstOrNull;
      if (hit == null) return ask('缺少可见依据。请补充原句。');
      citations.add(hit['ref']);
      final String quote = hit['quote'];
      if (quote.contains('只有')) conclusion = '节奏指向唯一来人，建议弱化，避免提前泄露身份。';
      if (quote.contains('大家')) conclusion = '多人共用这种节奏，不能据此锁定身份，可以保留。';
    }
    final search = RegExp(r'(记忆|资料|规划)[：:]([^，。\n]+)').firstMatch(goal);
    if (search != null) {
      final name = search[1] == '记忆' ? 'knowledge' : 'search';
      if (!tools.contains(name)) return ask('当前范围不含所需材料，能否提供依据？');
      if (seen(name) == null) return tool(name, {'query': search[2]});
      final hits = seen(name)['matches'] as List;
      if (hits.isEmpty) return ask('在获准范围内未查到，能补充原句吗？');
      citations.addAll(hits.map<String>((e) => e['ref']));
      conclusion = hits.map((e) => e['quote']).join('；');
    }
    final two = goal.contains('两版') || goal.contains('两稿');
    final blind = goal.contains('盲读');
    final count = goal.contains('双盲读') ? 2 : 1;
    if (two || blind) {
      final collab = j['collaboration'];
      if (collab == null || two && !collab['deliverables'].contains('draft')) {
        return ask('本轮未授权所需的独立工作，是否改由主创单独处理？');
      }
      final spawned = history
          .where((e) => e['decision']?['name'] == 'spawn')
          .toList();
      if (spawned.length < count) {
        return {
          'kind': 'delegate',
          'name': 'spawn',
          'args': {
            'key': 'independent-${spawned.length}',
            'mode': two ? 'scoped' : 'fresh',
            'question': two ? collab['neutralTrial']['question'] : '最先注意到什么？',
            'purpose': '提供独立视角',
            'deliverable': two ? 'draft' : 'observation',
            'until': j['until'],
            'stop': two ? collab['neutralTrial']['stop'] : '只交一份',
            'refs': [],
            'preset': null,
          },
        };
      }
      final waits = history
          .where((e) => e['decision']?['name'] == 'wait')
          .toList();
      if (waits.length < count) {
        final run = spawned[waits.length]['observation']['run'];
        if (run == null) return ask('当前不能发起独立任务，请核对授权。');
        return {
          'kind': 'delegate',
          'name': 'wait',
          'args': {'key': 'collect-${waits.length}', 'run': run},
        };
      }
      if (waits.any((e) => e['observation']['report'] == null)) {
        return ask('独立结果缺失。是否只参考已收到的意见？');
      }
      if (blind) conclusion = '仅作读者反应参考，不能凭初读认定人物身份。';
    }
    if (goal.contains('提问') || goal.contains('先问')) return ask('这次需要保留哪条线索？');
    if (j['canEdit'] == false || goal.contains('建议') || goal.contains('判断')) {
      return answer(conclusion ?? '仅凭选段无法确定身份是否泄露，需要前文证据。', citations);
    }
  }
  if (goal.contains('明日再拆信') && text.contains('信封')) {
    return {'kind': 'replace', 'text': '林舟决定明日再拆信。城北发生火灾。', 'refs': []};
  }
  final short = text.replaceAll(RegExp('非常|十分|有些|慢慢地|轻轻地'), '');
  final alternate = trial || goal.contains('补充：');
  final fragment = text.contains('门')
      ? (alternate
            ? '门外传来轻轻的叩响。'
            : text == '门响了。'
            ? '有人叩门。'
            : '门响了。')
      : alternate
      ? '片刻后，$text'
      : short != text && short.trim().isNotEmpty
      ? short
      : '$text一切又静了下来。';
  return {
    'kind': 'replace',
    'text': fragment,
    'refs': citations,
    if (uses.isNotEmpty) 'uses': uses,
  };
}
