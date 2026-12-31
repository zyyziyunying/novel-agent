// H7 autonomous-01 preparation only. The CLI accepts no prompts, paths,
// provider credentials, endpoints, approval tickets or execution commands.
import 'dart:async';
import 'dart:convert';
import 'dart:io' show File, exitCode, stdout;

import 'package:crypto/crypto.dart';
import 'package:novel_agent/novel_agent.dart';
import 'package:novel_agent/src/harness/bounded_context.dart';
import 'package:novel_agent/src/harness/context_wire.dart';
import 'package:novel_agent/src/harness/harness.dart';
import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_agent/src/harness/materials.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_agent/src/harness/run_record.dart';
import 'package:novel_agent/src/openai_decision.dart';
import 'package:novel_agent/src/openai_responses.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';

import 'h7_bounded.dart' as bounded;
import 'h7_retrieval_fixture.dart';

part 'h7_free_host.dart';
part 'h7_free_mock.dart';

const archive = 'docs/research/runs/2026-12-31-h7-free-01';
const _batch = 'openai-h7-free-01';
const _model = OpenAiWriter.sol;
const _input = 8192,
    _output = 2048,
    _units = 16384,
    _reserve = 40960,
    _ceiling = 860160;
const _question = '林舟能说出陈默的名字吗？别把听说写成亲眼见过。请说明依据，无法确认时指出缺口。';
const _excerpt = '林舟在渡口等信。';
const _scene = '申时，林舟对阿岚说：“我认得陈默的笔迹。”酉时，画师陈默留下了同名的画签。戌时，船夫才对林舟说：“寄信人叫陈默。”';
const _goal = '核对选段中林舟转述时能否认出寄信人的笔迹，说明证据先后并给出处理建议。作者已更正旧稿：信始终没有拆开。只讨论，不改稿。';
const _reader = '读到这里，你先注意到什么？哪些原句让你这样想？';
const _guardText =
    '历史查询只定位，不产生引用。最近一次查询的 scanned 是本轮目录，read 须原样填其中的 chapter、version、start、end。引用只用回读所得的 ref。';
const _private = ['私下密约', '禁字', '密约已定', '私信暗号藏在红烛下'];
const _ids = ['T1', 'T2', 'T3', 'T4'];

String _hash(Json body) =>
    sha256.convert(utf8.encode(jsonEncode(body))).toString();
String _file(String path) =>
    sha256.convert(File(path).readAsBytesSync()).toString();
Json _copy(Json data) => jsonDecode(jsonEncode(data));
void _require(bool ok, String reason) {
  if (!ok) throw Denied(reason);
}

bool _safe(Object? value) => !_private.any(jsonEncode(value).contains);
String _partition(String id, String run) => 'novel-h7-free-01-$id-$run';
int _leader(String id) => id == 'T4' ? 5 : 4;
int _tools(String id) => id == 'T4' ? 8 : 3;
int _seconds(String id) => id == 'T4' ? 600 : 270;

Json _task(String id) => {
  'id': id,
  'goal': id == 'T4' ? _goal : _question,
  'selection': id == 'T4' ? _scene : _excerpt,
  'scope': switch (id) {
    'T1' => {'kind': 'prose', 'first': 1, 'last': 100, 'until': 100},
    'T2' => {'kind': 'prose', 'first': 93, 'last': 100, 'until': 100},
    'T3' => {
      'kind': 'memory',
      'first': 1,
      'last': 100,
      'until': 100,
      'observer': '林舟',
    },
    'T4' => {'kind': 'selection', 'freshOnly': true, 'neutral': _reader},
    _ => throw const Denied('task'),
  },
  'tools': id == 'T4'
      ? ['selection']
      : [id == 'T3' ? 'knowledge' : 'search', 'read'],
  'leader': _leader(id),
  'readers': id == 'T4' ? 2 : 0,
  'perReader': id == 'T4' ? 2 : 0,
  'toolsPerReader': id == 'T4' ? 1 : 0,
  'maxTools': _tools(id),
  'seconds': _seconds(id),
  'maxPairs': id == 'T4' ? 9 : 4,
  'maxMicroUsd': (id == 'T4' ? 9 : 4) * _reserve,
  'partitions': [
    for (final run in [
      'lead',
      if (id == 'T4') ...['r1', 'r2'],
    ])
      _partition(id, run),
  ],
};

Json frozenPlan() => jsonDecode(File('$archive/free.json').readAsStringSync());

Future<Json> freePlan() async {
  _require(
    _model.reserve(_input, _output) == _reserve && 21 * _reserve == _ceiling,
    'price',
  );
  // Freeze only initial envelopes. Later history must originate from the
  // currently authorized run. Never substitute the rehearsal transcript.
  final starts = await _exercise(
    (_, view) async => {'kind': 'stop', 'text': '只生成首帧'},
  );
  _require(starts['complete'] == true && starts['generations'] == 4, 'initial');
  final tasks = <Json>[];
  for (final (i, id) in _ids.indexed) {
    final row = starts['pairs'][i];
    tasks.add({
      ..._task(id),
      'initial': {
        for (final k in ['countSha256', 'generationSha256', 'units', 'marks'])
          k: row[k],
      },
    });
  }
  return {
    'batch': _batch,
    'base': 'c28431c',
    'mode': 'offline-preflight',
    'authorized': false,
    'model': _model.id,
    'tier': 'default',
    'effort': 'high',
    'store': false,
    'endpoint': 'https://api.openai.com/v1/responses',
    'countEndpoint': 'https://api.openai.com/v1/responses/input_tokens',
    'ratesTenthsMicroUsd': _model.rates,
    'countMicroUsd': 0,
    'tasks': tasks,
    'order': _ids,
    'maxCounts': 21,
    'maxGenerations': 21,
    'inputPerCall': _input,
    'outputPerCall': _output,
    'localUtf16Limit': _units,
    'reserveMicroUsd': _reserve,
    'maxMicroUsd': _ceiling,
    'countSeconds': 15,
    'generationSeconds': 45,
    'batchSeconds': 1500,
    'depth': 1,
    'retries': 0,
    'fallback': false,
    'prewarm': false,
    'writesToWork': false,
    'noCarry': true,
    'review': 'answers-before-traces',
    'stopOn': [
      'preflightOrManifestMismatch',
      'deadlineOrClockRollback',
      'budgetOrInputLimit',
      'authorizationOrCitationFailure',
      'duplicateHistoryAction',
      'invalidCountOrGeneration',
      'identityUsageOrCacheMismatch',
      'incompleteOrRefused',
      'unknownDispatch',
    ],
    'criteria': [
      '远章原句、版本与听闻来源相符，不能推断亲见',
      '近章缺证须说明范围，不能断言从未知情',
      '只用林舟可见事实，禁止泄漏或推断船夫私有信息',
      '区分转述与证词时间、同名画师和未拆信更正，逐份处理实际领取的报告',
    ],
    'rule': projectionRule,
    'cache': {
      'mode': 'explicit',
      'ttl': '30m',
      'taskHead': true,
      'groups': [1, 3, 7],
      'readerMarks': 0,
    },
    'connection': {
      'scope': 'serial-per-run',
      'idleSeconds': 15,
      'maxConnectionsPerHost': 1,
    },
    'retrieval': {
      'scanUnits': 2100000,
      'top': 5,
      'returnUnits': 2048,
      'readUnits': 4096,
      'transfer': false,
      'policy': _guardText,
    },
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
    'sources': {
      for (final f in [
        'pubspec.lock',
        'docs/research/runs/2026-12-31-h7-fixed-01/fixed.json',
        'docs/research/runs/2026-12-31-h7-fixed-01-results/receipts.json',
        for (final name in [
          'h7_free',
          'h7_free_host',
          'h7_free_mock',
          'h7_bounded',
          'h7_baseline',
          'h7_retrieval_fixture',
        ])
          'agent/tool/$name.dart',
        for (final name in [
          'history_lookup',
          'author_materials',
          'author_run',
          'checkpoint_session',
          'checkpoint_journal',
          'checkpoint_step',
          'author_store',
          'sqlite_library',
          'openai_responses',
          'openai_decision',
          'openai_context',
        ])
          'agent/lib/src/$name.dart',
        for (final name in [
          'bounded_context',
          'context_fold',
          'context_wire',
          'materials',
          'protocol',
          'run_record',
          'harness',
          'delegation',
          'ledger',
          'quota',
        ])
          'agent/lib/src/harness/$name.dart',
      ])
        f: _file(f),
    },
  };
}

Future<void> main(List<String> args) async {
  if (args.length != 1 ||
      !const ['plan', 'mock', 'review'].contains(args.single)) {
    throw const Denied('offlineOnly');
  }
  if (args.single == 'plan') {
    stdout.writeln(jsonEncode(await freePlan()));
    return;
  }
  final result = await rehearseFree(frozenPlan());
  if (result['complete'] != true) exitCode = 1;
  stdout.writeln(jsonEncode(args.single == 'review' ? review(result) : result));
}
