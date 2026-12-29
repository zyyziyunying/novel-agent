import 'dart:convert';
import 'package:novel_agent/src/harness/ledger.dart';

import 'package:novel_agent/src/harness/harness.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_agent/src/model.dart' show OfflineDecisionModel;
import 'package:novel_contracts/novel_contracts.dart';

import '../door.dart';
import '../transport_test.dart' show prompt, reply;
import 'scenario.dart';

Future<Json> interview(Json input) async {
  final jobs = observed(input, 'spawn');
  if (jobs.isEmpty) return spawn('which', question: '哪一处声音让你改判？');
  final reports = observed(input, 'wait');
  if (reports.isEmpty) return waitFor(jobs.single['run']);
  final more = observed(input, 'followup');
  if (more.isEmpty) return follow(jobs.single['run'], '还有没有相反的依据？');
  if (reports.length == 1) return waitFor(more.single['run']);
  return say('answer', '核对后保留分歧。');
}

Future<Json> stopBranch(Json input) async {
  final jobs = observed(input, 'spawn');
  if (jobs.isEmpty) return spawn('trial');
  if (observed(input, 'cancel').isEmpty) return cancel(jobs.single['run']);
  return say('answer', '另行查证');
}

/// Keep causal order and role bindings. SDK wall time and private model
/// metadata are omitted. Test both fresh grants and an explicit follow-up.
Future<List<Json>> replay() async {
  final records = <Json>[];
  for (final (name, policy, quote) in <(String, Decide, String)>[
    ('zero', lead, shared),
    ('spontaneous', lead, unique),
    ('pair', pair, unique),
    ('followup', interview, unique),
    ('cancel', stopBranch, unique),
  ]) {
    final wires = <Json>[];
    final t = teamFor(
      policy,
      quote: quote,
      driver: (id, role) {
        if (name == 'cancel') return (model: null, script: reader);
        return (
          script: null,
          model: OfflineDecisionModel(
            work: 'book',
            role: role,
            respond: (wire) async {
              final input = prompt(wire);
              final decision =
                  (input['history'] as List).any((e) => e['followup'] != null)
                  ? say('answer', '未见反证', ['e1'])
                  : await reader(input);
              wires.add({
                'session': id,
                'role': role.name,
                'wireDigest': digest(wire),
                'input': input,
                'decision': decision,
              });
              return reply(decision);
            },
          ),
        );
      },
    );
    try {
      final result = await t.leader.start();
      await t.drained;
      records.add({
        'scenario': name,
        'scope': t.ledger.scope,
        'actions': [
          for (final e in t.leader.trace)
            if (e['kind'] == 'observed')
              {
                'action': e['action'],
                'request': e['decision'],
                'observation': e['observation'],
              },
        ],
        'wires': wires,
        'result': result,
        'jobs': t.ledger.jobs,
        'events': t.ledger.events,
        'charges': t.ledger.charges,
      });
    } finally {
      t.ledger.close();
    }
  }
  return records;
}

Future<void> main() async {
  for (final row in await replay()) {
    print(jsonEncode(row));
  }
}
