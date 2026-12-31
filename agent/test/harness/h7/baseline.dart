import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:novel_agent/src/harness/harness.dart';
import 'package:novel_agent/src/harness/run_record.dart';
import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_agent/src/harness/skills.dart';
import 'package:novel_contracts/novel_contracts.dart';

import '../door.dart';
import '../h2/scenario.dart';

String fingerprint(Object value) =>
    sha256.convert(utf8.encode(jsonEncode(value))).toString();

// Fixed actions keep the experiment independent of how much old history
// the driver sees. Run handles are learned only from successful spawns.
Future<Json> playback(
  String variant, {
  ReplayView? view,
  void Function(RunRecords, Json)? inspect,
}) async {
  final inputs = <Json>[];
  final runs = <String>[];
  var step = 0;
  late Harness h;
  late RunRecords records;
  final readersInputs = <String, List<Json>>{};
  h = Harness(
    workspace: 'fixture',
    revision: 42,
    id: 'door',
    goal: goal,
    target: 7,
    permission: 1,
    selection: passage(),
    room: roomFor(unique),
    maxSteps: 16,
    maxTools: 14,
    now: () => 0,
    deadline: 10000,
    newReference: references('ref-4'),
    skills: methods,
    decide: (raw) => records.decide(h.id, raw, (input) async {
      inputs.add(input);
      final i = step++;
      if (i == 0) {
        return tool('read', input['catalog'][variant == 'share' ? 0 : 1]);
      }
      if (i == 1) return spawn('a', blind: true);
      if (i == 2 || i == 3) runs.add(observed(input, 'spawn').last['run']);
      if (i == 2) return spawn('b', blind: true);
      if (i == 3 || i == 4) return waitFor(runs[1]);
      if (i == 5) return waitFor(runs[0]);
      if (i == 6) return spawn('scoped', refs: ['ref-4']);
      if (i == 7) return say('ask', '继续核对吗？');
      if (variant == 'cancel') h.stop();
      if (variant == 'correct') h.correct(8);
      if (variant == 'revoke') h.revoke(2);
      return {
        ...say('answer', '只采用第一份。', [
          variant == 'citation' ? 'wrong' : '${runs[0]}/e1',
        ]),
        'uses': [
          for (final run in runs)
            {
              'run': variant == 'report' && run == runs[1] ? 'absent' : run,
              'adopt': run == runs[0],
              'reason': run == runs[0] ? '符合原文' : '另有解释',
            },
        ],
      };
    }, view: view),
  );

  final db = RunLedger.create(scope: Delegation.scopeOf(h), now: h.now);
  var readers = 0;
  final t = Delegation(
    leader: h,
    ledger: db,
    protectPrivateReads: true,
    driver: (id, role) {
      final index = ++readers;
      return (
        model: null,
        script: (raw) => records.decide(id, raw, (input) async {
          (readersInputs[id] ??= []).add(input);
          final a = await reader(input);
          if (a['kind'] == 'answer') {
            a['text'] = index == 1 ? '节奏很熟悉' : '像偶然的声响';
          }
          return a;
        }),
      );
    },
  );
  records = RunRecords(t);
  try {
    await h.supplement('note', '别猜身份。');
    final first = await h.start();
    if (first['kind'] != 'ask') throw StateError(first.toString());
    final result = await h.wake('again', '继续，保留分歧。');
    await t.drained;
    inspect?.call(records, inputs.last);
    final jobs = db.jobs;
    final frames = [
      ...inputs,
      for (final job in jobs) ...readersInputs[job['session']]!,
    ];
    return {
      'sha256': frames.map(fingerprint).toList(),
      'bytes': [for (final j in frames) utf8.encode(jsonEncode(j)).length],
      'result': result['reason'] ?? result['kind'],
      'jobs': jobs.length,
      'consumed': db.events.where((e) => e['kind'] == 'consumed').length,
      'transfer': observed(inputs[7], 'spawn').last['gap'] ?? 'granted',
    };
  } finally {
    db.close();
  }
}

const cases = [
  'private',
  'share',
  'citation',
  'report',
  'cancel',
  'correct',
  'revoke',
];
Future<void> main() async {
  print(
    jsonEncode({
      for (final mode in [null, ...ReplayView.values])
        mode?.name ?? 'full': {
          for (final c in cases) c: await playback(c, view: mode),
        },
    }),
  );
}
