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
import 'package:novel_agent/src/openai_context.dart';
import 'package:novel_agent/src/openai_explicit.dart';
import 'package:novel_agent/src/openai_responses.dart';
import 'package:novel_contracts/novel_contracts.dart';

import 'context_metrics.dart';

part 'l1_plan.dart';
part 'l1_book.dart';
part 'l1_session.dart';
part 'l1_transport.dart';
part 'l1_pair.dart';
part 'l1_cache.dart';
part 'l1_cache_wire.dart';
part 'l1_cache_receipt.dart';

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
  final pair = plan['batch'] == _pair;
  final expected = pair ? pairPlan() : l1Plan();
  _require(
    (pair || plan['batch'] == _pilot) &&
        plan['mode'] == 'live' &&
        digest(plan) == digest(expected) &&
        a['approve'] == approvalId(plan) &&
        a['ratesAndBalanceVerified'] == true &&
        a['countsAndGenerations'] == true &&
        a['maxMicroUsd'] == expected['maxMicroUsd'] &&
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
      case 'plan' || 'pair-v2-plan':
        final plan = command == 'plan' ? l1Plan() : pairPlan();
        stdout.writeln(
          jsonEncode({
            'digest': digest(plan),
            'approvalId': approvalId(plan),
            ...plan,
          }),
        );
      case 'mock' || 'pair-v2-mock':
        local.createSync();
        final report = command == 'mock'
            ? await rehearseL1(local.createTempSync('l1-mock-'))
            : await rehearsePair(local.createTempSync('l1-pair-mock-'));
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
      case 'pair-v2-metrics':
        // Only the previously unblinded V2 baseline has this view.
        stdout.writeln(
          jsonEncode(pairUsageSummary(_Book.read(local, false, pair: true))),
        );
      case 'pair-inspect':
        stdout.writeln(
          jsonEncode(_Book.read(local, false, pair: true, archivedPair: true)),
        );
      case 'pair-v2-inspect' || 'pair-v2-review' || 'pair-v2-reverse':
        final report = _Book.read(local, false, pair: true);
        stdout.writeln(
          jsonEncode(
            command == 'pair-v2-inspect'
                ? report
                : pairReview(report, reverse: command == 'pair-v2-reverse'),
          ),
        );
      case 'execute' ||
          'pair-execute' ||
          'pair-v2-execute' ||
          'cache-fixed-execute' ||
          'cache-fixed02-execute' ||
          'cache-fixed03-execute' ||
          'cache-fixed04-execute' ||
          'cache-free-execute':
        throw const Denied('retired');
      case 'cache-fixed-plan' ||
          'cache-fixed02-plan' ||
          'cache-fixed03-plan' ||
          'cache-fixed04-plan':
        stdout.writeln(
          jsonEncode(
            _frozenCache(
              'fixed',
              archive: command == 'cache-fixed-plan'
                  ? '01'
                  : command.split('-')[1].substring(5),
            ),
          ),
        );
      case 'cache-fixed-inspect' ||
          'cache-fixed02-inspect' ||
          'cache-fixed03-inspect':
        stdout.writeln(
          jsonEncode(
            _Book.read(
              local,
              false,
              cache: 'fixed',
              fixedArchive: command == 'cache-fixed-inspect'
                  ? '01'
                  : command.split('-')[1].substring(5),
            ),
          ),
        );
      case 'cache-free-plan':
        stdout.writeln(jsonEncode(_frozenCache('free', archive: '04')));
      case 'cache-fixed04-mock' ||
          'cache-fixed04-inspect' ||
          'cache-free02-plan' ||
          'cache-free02-mock' ||
          'cache-free02-inspect' ||
          'cache-free02-execute' ||
          'cache-free02-review':
        await _cacheCommand(command, local);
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
