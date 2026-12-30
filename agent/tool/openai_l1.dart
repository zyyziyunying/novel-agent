// OpenAI L1. Plan by default. Public rehearsal and the one eligible live
// slice have disjoint inputs, transports, journals and authorizations.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:novel_agent/src/harness/author_fixture.dart';
import 'package:novel_agent/src/harness/harness.dart';
import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_agent/src/harness/materials.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_agent/src/harness/skills.dart';
import 'package:novel_agent/src/harness/trial.dart';
import 'package:novel_agent/src/openai_decision.dart';
import 'package:novel_agent/src/openai_responses.dart';
import 'package:novel_contracts/novel_contracts.dart';

part 'l1_plan.dart';
part 'l1_book.dart';
part 'l1_session.dart';

void _require(bool ok, String reason) {
  if (!ok) throw Denied(reason);
}

String _root() => Directory.current.resolveSymbolicLinksSync();
String approvalId(Json p) => digest([_root(), p]);

void checkApproval(Json plan, String line, DateTime now) {
  final a = object(jsonDecode(line), {
    'approve',
    'checkedUtc',
    'ratesAndBalanceVerified',
    'countsAndGenerations',
    'maxMicroUsd',
  });
  final at = DateTime.parse(a['checkedUtc']);
  _require(
    plan['batch'] == _pilot &&
        plan['mode'] == 'live' &&
        digest(plan) == digest(l1Plan()) &&
        a['approve'] == approvalId(plan) &&
        a['ratesAndBalanceVerified'] == true &&
        a['countsAndGenerations'] == true &&
        a['maxMicroUsd'] == _pilotLimit &&
        at.isUtc &&
        !now.isBefore(at) &&
        now.difference(at) < const Duration(minutes: 10) &&
        now.isBefore(DateTime.parse(_expires)),
    'approval',
  );
}

Future<void> main(List<String> args) async {
  try {
    _require(args.length <= 1, 'args');
    final command = args.isEmpty ? 'plan' : args.single;
    final local = Directory('${_root()}/.local');
    switch (command) {
      case 'plan':
        final plan = l1Plan();
        stdout.writeln(
          jsonEncode({
            'digest': digest(plan),
            'approvalId': approvalId(plan),
            ...plan,
          }),
        );
      case 'mock':
        local.createSync();
        final report = await rehearseL1(local.createTempSync('l1-mock-'));
        stdout.writeln(jsonEncode(report));
        if (report['complete'] != true) exitCode = 1;
      case 'inspect' || 'review' || 'reverse':
        final report = _Book.read(local, false);
        stdout.writeln(
          jsonEncode(
            command == 'inspect'
                ? report
                : blindReview(report, reverse: command == 'reverse'),
          ),
        );
      case 'execute':
        _require(
          Platform.script.toFilePath() ==
              '${_root()}/agent/tool/openai_l1.dart',
          'root',
        );
        final p = l1Plan();
        final line = stdin.readLineSync() ?? '';
        checkApproval(p, line, DateTime.now().toUtc());
        local.createSync();
        final book = _Book(local, p, checked: jsonDecode(line)['checkedUtc']);
        final key = Platform.environment['OPENAI_API_KEY'] ?? '';
        _require(
          RegExp(r'^[a-zA-Z0-9._-]{12,512}$').hasMatch(key),
          'credential',
        );
        final report = await _batch(book, key: key);
        stdout.writeln(
          jsonEncode({
            'complete': report['complete'],
            'stopped': report['stopped'],
          }),
        );
        if (report['complete'] != true) exitCode = 1;
      default:
        throw const Denied('args');
    }
  } on Object catch (e) {
    stderr.writeln(
      'L1 未完成（${e is Denied ? e.reason : "invalid"}）。请核对清单或只读查账，不得重发。',
    );
    exitCode = 64;
  }
}
