// Explicitly offline: no provider settings, credential or user-data arguments.
import 'dart:convert';
import 'dart:io';
import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_agent/src/harness/trial.dart';

Future<void> main(List<String> args) async {
  try {
    switch (args) {
      case [] || ['plan']:
        for (final b in TrialBatch.values) {
          final p = trialPlan(b);
          stdout.writeln(jsonEncode({'digest': digest(p), ...p}));
        }
      case ['mock', final name]:
        final b = TrialBatch.values.byName(name);
        final file = RunFile.create();
        stderr.writeln(file.ticket);
        final report = await rehearse(b, file);
        stdout.writeln(jsonEncode(report));
        if (report['complete'] != true) exitCode = 1;
      case ['inspect']:
        final file = RunFile.fromTicket(stdin.readLineSync() ?? '');
        stdout.writeln(jsonEncode(TrialJournal.inspect(file)));
      default:
        throw const FormatException();
    }
  } on Object {
    stderr.writeln('仅限合成演练。请核对计划、票据和命令 plan / mock l0 / mock l1 / inspect。');
    exitCode = 64;
  }
}
