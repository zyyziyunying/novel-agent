// H7 fixed-01 offline preflight. No transport, credentials or execute mode.
import 'dart:async';
import 'dart:convert';
import 'dart:io' show File, exitCode, stdout;

import 'package:crypto/crypto.dart';
import 'package:novel_agent/src/harness/bounded_context.dart';
import 'package:novel_agent/src/harness/context_wire.dart';
import 'package:novel_agent/src/harness/ledger.dart' show Denied;
import 'package:novel_agent/src/harness/materials.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_agent/src/openai_decision.dart';
import 'package:novel_agent/src/openai_responses.dart';
import 'package:novel_contracts/novel_contracts.dart';

import 'h7_baseline.dart' as base;
import 'h7_bounded.dart' as bounded;

part 'h7_fixed_mock.dart';

const archive = 'docs/research/runs/2026-12-31-h7-fixed-01';
const _cases = 'docs/research/runs/2026-12-31-h75/cases.json';
const _model = OpenAiWriter.sol;
const _batch = 'openai-h7-fixed-01';
const _arms = ['F0', 'F1'];
const _frames = 6, _calls = 12;
const _units = 16384, _input = 16384, _output = 2048;
const _reserve = 61440, _ceiling = 737280;
const _countSeconds = 15, _generateSeconds = 45, _batchSeconds = 780;

void _check(bool value, String reason) {
  if (!value) throw Denied(reason);
}

String _hash(Json body) =>
    sha256.convert(utf8.encode(jsonEncode(body))).toString();
String _partition(String arm) => 'novel-h7-fixed-01-$arm-sol';
String _file(String path) =>
    sha256.convert(File(path).readAsBytesSync()).toString();

final class _Frame {
  _Frame(this.arm, this.number, this.view, this.measure)
    : wire = ContextWire.build(view, Breakpoints.spaced, child: false);
  final String arm;
  final int number;
  final Json view, measure;
  final ContextWire wire;
  Json get generation => {
    ...wire.generation,
    'prompt_cache_key': _partition(arm),
  };
  Json get seal {
    wire.verify(view, Breakpoints.spaced, child: false);
    final body = generation;
    final text = jsonEncode(body);
    _check(
      text.length <= _units && jsonEncode(wire.count).length <= _units,
      'localLimit',
    );
    _check(
      _hash(wire.generation) == measure['wireSha256'] &&
          measure['lostRefs'].isEmpty &&
          measure['requiredCount'] == 1,
      'projection',
    );
    return {
      'frame': number,
      'segment': measure['segment'],
      'ranges': measure['ranges'],
      'marks': wire.marks,
      'commonBytes': measure['commonBytes'],
      'markedBytes': measure['markedBytes'],
      'projectionUnits': wire.units,
      'generationUnits': text.length,
      'generationBytes': utf8.encode(text).length,
      'countSha256': _hash(wire.count),
      'generationSha256': _hash(body),
      'projectionSha256': measure['wireSha256'],
    };
  }
}

// Rebuild only the first six observations of the H7.5 (100,20,first,literal)
// fixture. The remaining fields in the historical view confer no call rights.
Future<List<_Frame>> _replay() async {
  _check(
    _file(_cases) ==
        '1827a3b700d9651e9cb7825a8b2eae5a3f6c4b95bf4533bab7b6df141c91b533',
    'fixture',
  );
  final List probes = jsonDecode(File(_cases).readAsStringSync())['probes'];
  final String word = probes.first['word'];
  final quote = ('潮' * 300 + probes.map((p) => p['line']).join())
      .padRight(2000, '雨')
      .substring(192, 639);
  ReadingRoom room(int n, int start, String text) =>
      ReadingRoom(base.work, 100, [
        Passage(
          work: base.work,
          chapter: n,
          version: 'v$n',
          start: start,
          end: start + text.length,
          load: () => text,
        ),
      ]);
  final far = room(2, 192, quote), near = room(99, 0, base.chapter(99, 100));
  final task = <String, dynamic>{
    'goal': '核实获准材料中的「$word」，无依据时说明缺口。',
    'target': 1,
    'permission': 1,
    'policy': 'h1-v1',
    'selection': Selection(
      base.work,
      'c100',
      'v100',
      base.chapter(100, 100),
      0,
      8,
    ).visible,
    'until': 100,
    'tools': [Tool.search.description],
  };
  final events = <Json>[];
  for (var i = 1; i <= _frames; i++) {
    final args = {'query': i == 1 ? word : base.marker(i)};
    final obs = (i == 1 ? far : near).query(
      Tool.search,
      args,
      () => 'e$i',
      (_) {},
    );
    events.add({
      'decision': {'kind': 'tool', 'name': 'search', 'args': args},
      'observation': obs,
    });
  }
  final pin = digest(events.first['observation']['matches'].single);
  final result = <_Frame>[];
  for (final arm in _arms) {
    final binding = bounded.binding(
      run: arm,
      revision: digest([100, 'literal', 'first', 20]),
    );
    late Json measure;
    final context = BoundedContext(
      compress: arm == 'F1',
      onMeasure: (m) => measure = m,
    );
    final history = <ContextEvent>[];
    for (var i = 1; i <= _frames; i++) {
      history.add(ContextEvent(binding, i, events[i - 1]));
      final frame = ContextFrame(
        binding: binding,
        task: task,
        events: history,
        remaining: {
          'tools': 20 - i,
          'decisions': 21 - i,
          'readUnitsPerQuery': 4096,
          'time': 10000 - i,
        },
        budget: bounded.budget(_units),
        requiredRefs: {'e1'},
      );
      await context.decide(
        read: (_) => frame,
        verify: (ref, hit) => ref == 'e1' && digest(hit) == pin,
        script: (view) async {
          result.add(_Frame(arm, i, view, measure));
          return {'kind': 'stop', 'text': '离线冻结'};
        },
      );
    }
  }
  return result;
}

Json _plan(List<_Frame> frames) {
  _check(
    _model.reserve(_input, _output) == _reserve &&
        _arms.length * _frames == _calls &&
        _reserve * _calls == _ceiling,
    'budget',
  );
  final seals = [for (final f in frames) f.seal];
  for (var i = 0; i < _frames; i++) {
    final a = seals[i], b = seals[i + _frames];
    _check(
      a['segment'] == 0 &&
          b['segment'] == (i < 4 ? 0 : 1) &&
          (a['countSha256'] == b['countSha256']) == (i < 4) &&
          a['generationSha256'] != b['generationSha256'],
      'contrast',
    );
  }
  return {
    'batch': _batch,
    'base': '1ecda80',
    'mode': 'offline-preflight',
    'authorized': false,
    'fixture': {
      'chapters': 100,
      'turns': 20,
      'position': 'first',
      'probe': 'literal',
      'source': {
        'chapter': 2,
        'version': 'v2',
        'start': 192,
        'end': 639,
        'ref': 'e1',
      },
      'pinSha256': digest(
        frames.first.view['history'].first['observation']['matches'].single,
      ),
    },
    'model': _model.id,
    'effort': 'high',
    'tier': 'default',
    'store': false,
    'endpoint': 'https://api.openai.com/v1/responses',
    'countEndpoint': 'https://api.openai.com/v1/responses/input_tokens',
    'ratesTenthsMicroUsd': _model.rates,
    'countMicroUsd': 0,
    'preflight': {
      'separateApproval': true,
      'verifyWithinSeconds': 600,
      'require': [
        'model',
        'rates',
        'freeCount',
        'noExtras',
        'balance',
        'monthlyLimit',
      ],
      'onFailure': 'stop-no-resume',
      'onUnknownGeneration': 'hold-full-reserve',
    },
    'inputPerCall': _input,
    'outputPerCall': _output,
    'localUtf16Limit': _units,
    'maxCounts': _calls,
    'maxGenerations': _calls,
    'reserveMicroUsd': _reserve,
    'armMicroUsd': _reserve * _frames,
    'maxMicroUsd': _ceiling,
    'countSeconds': _countSeconds,
    'generationSeconds': _generateSeconds,
    'batchSeconds': _batchSeconds,
    'maxTools': 0,
    'maxChildren': 0,
    'writesToWork': false,
    'retries': 0,
    'fallback': false,
    'dispatch': 'frozen-leader-no-action',
    'rule': projectionRule,
    'cache': {
      'mode': 'explicit',
      'ttl': '30m',
      'prewarm': false,
      'groups': [1, 3, 7],
      'taskHead': true,
    },
    'connection': {
      'scope': 'serial-per-arm',
      'idleSeconds': 15,
      'maxConnectionsPerHost': 1,
    },
    'arms': [
      for (final arm in _arms)
        {
          'id': arm,
          'partition': _partition(arm),
          'compress': arm == 'F1',
          'frames': [
            for (final (i, f) in frames.indexed)
              if (f.arm == arm) seals[i],
          ],
        },
    ],
    'sources': {
      for (final path in [
        'pubspec.lock',
        _cases,
        'docs/research/runs/2026-12-31-h75/matrix.jsonl',
        'docs/research/runs/2026-12-31-h75/verify.py',
        'docs/research/runs/2026-12-31-h72/template.json',
        for (final file in [
          'h7_baseline',
          'h7_bounded',
          'h7_acceptance',
          'h7_fixed',
          'h7_fixed_mock',
        ])
          'agent/tool/$file.dart',
        for (final file in [
          'openai_responses',
          'openai_context',
          'openai_decision',
        ])
          'agent/lib/src/$file.dart',
        for (final file in [
          'bounded_context',
          'context_fold',
          'context_wire',
          'materials',
          'protocol',
        ])
          'agent/lib/src/harness/$file.dart',
      ])
        path: _file(path),
    },
  };
}

Future<Json> fixedPlan() async => _plan(await _replay());
Json frozenPlan() => jsonDecode(File('$archive/fixed.json').readAsStringSync());

Future<void> main(List<String> args) async {
  if (args.length != 1 || !const ['plan', 'mock'].contains(args.single)) {
    throw const Denied('offlineOnly');
  }
  if (args.single == 'plan') {
    stdout.writeln(jsonEncode(await fixedPlan()));
    return;
  }
  final report = await rehearseFixed(frozenPlan());
  stdout.writeln(jsonEncode(report));
  if (report['complete'] != true) exitCode = 1;
}
