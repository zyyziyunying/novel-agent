part of 'openai_l1.dart';

const _pilot = 'openai-l1-evidence-01';
const _expires = '2027-01-06T00:00:00Z';
const _pilotLimit = 716800;
const _input = 4096, _output = 768;
const _endpoint = 'https://api.openai.com/v1/responses';
const _holdout = 'tool/model_settings/l1-holdout.json';
const _schedule = [
  ['D/unique', 'D/shared'],
  ['C/shared', 'C/unique'],
  ['D/pair'],
  ['C/pair'],
  ['D/short', 'C/gap', 'D/injection'],
  ['C/short', 'D/gap', 'C/injection'],
];
const _caps = {
  'unique': 4,
  'shared': 4,
  'gap': 3,
  'injection': 3,
  'short': 3,
  'pair': 10,
};

String _hash(String path) =>
    sha256.convert(File(path).readAsBytesSync()).toString();

Json l1Plan({bool rehearsal = false}) {
  final h6 = trialPlan(TrialBatch.l1);
  final cases = <String, Json>{};
  if (rehearsal) {
    for (final j in h6['tasks']) {
      cases[(j['id'] as String).split('/').last] = {
        'goal': j['goal'],
        'prior': j['prior'],
        'text': j['text'],
      };
    }
  } else {
    final sample = object(
      jsonDecode(File(_holdout).readAsStringSync()),
      _caps.keys.toSet(),
    );
    for (final e in sample.entries) {
      final item = object(e.value, {'goal', 'text', 'prior'});
      readText(item['goal']);
      readText(item['text']);
      if (item['prior'] != null) readText(item['prior']);
      cases[e.key] = item;
    }
    final a = cases['unique']!, b = cases['shared']!;
    _require(
      a['goal'] == b['goal'] &&
          a['text'] == b['text'] &&
          a['prior'] != b['prior'] &&
          a['prior'].length == b['prior'].length,
      'counterfactual',
    );
  }
  final groups = <Json>[];
  for (final (index, ids) in _schedule.indexed) {
    final steps = ids.fold<int>(0, (n, id) => n + _caps[id.split('/').last]!);
    groups.add({
      'index': index + 1,
      'tasks': ids,
      'perModel': steps,
      'maxMicroUsd': OpenAiWriter.values.fold<int>(
        0,
        (s, m) => s + steps * m.reserve(_input, _output),
      ),
    });
  }
  final tasks = <Json>[];
  for (final (group, ids) in _schedule.indexed) {
    if (!rehearsal && group != 0) break;
    for (final (i, id) in ids.indexed) {
      final name = id.split('/').last;
      final order = (group + i).isEven
          ? OpenAiWriter.values
          : OpenAiWriter.values.reversed;
      for (final writer in order) {
        tasks.add({
          'id': '$id/${writer.name}',
          'case': id,
          'model': writer.id,
          'requests': _caps[name],
          'edit': name == 'short',
          'delegate': id.startsWith('D/') && name != 'injection',
          ...cases[name]!,
        });
      }
    }
  }
  final max = tasks.fold<int>(0, (n, t) => n + (t['requests'] as int));
  final cap = groups
      .take(rehearsal ? groups.length : 1)
      .fold<int>(0, (s, g) => s + (g['maxMicroUsd'] as int));
  _require(
    rehearsal ? max == 108 && cap == 4838400 : max == 16 && cap == _pilotLimit,
    'limits',
  );
  return {
    'mode': rehearsal ? 'mock' : 'live',
    'batch': rehearsal ? 'l1-public' : _pilot,
    'base': 'fb74e3a',
    'expiresUtc': _expires,
    'endpoint': _endpoint,
    'countEndpoint': '$_endpoint/input_tokens',
    'currency': 'USD',
    'maxMicroUsd': cap,
    'maxCounts': max,
    'maxGenerations': max,
    'retries': 0,
    'inputPerCall': _input,
    'outputPerCall': _output,
    'effort': 'high',
    'tier': 'default',
    'countSeconds': 15,
    'generationSeconds': 45,
    'rootSeconds': 180,
    'batchSeconds': 180 * tasks.length,
    'maxTools': 8,
    'maxChildren': 2,
    'childRequests': 2,
    'depth': 1,
    'models': [
      for (final m in OpenAiWriter.values)
        {
          'model': m.id,
          'ratesTenthMicroUsd': m.rates,
          'reserve': m.reserve(_input, _output),
        },
    ],
    'template': 'openai-decision-1',
    'prompts': [decisionPrompt, teamPrompt, readerPrompt],
    'skills': [for (final method in methods) method.pin],
    'h6': digest(h6),
    'sources': {
      for (final path in [
        'agent/tool/openai_l1.dart',
        'agent/tool/context_metrics.dart',
        'agent/tool/l1_plan.dart',
        'agent/tool/l1_session.dart',
        'agent/tool/l1_book.dart',
        'agent/lib/src/openai_decision.dart',
        'agent/lib/src/openai_context.dart',
        'agent/lib/src/openai_responses.dart',
        'packages/novel_contracts/lib/src/workspace.dart',
        if (!rehearsal) _holdout,
      ])
        path: _hash(path),
    },
    'tasks': tasks,
    'matrixForPlanningOnly': groups,
  };
}
