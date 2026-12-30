// A real process dies after reservation, before the mock returns any usage.
import 'dart:io';
import 'package:novel_agent/src/harness/trial.dart';
import 'package:novel_agent/src/harness/ledger.dart';

Future<void> main() async {
  final file = RunFile.create();
  await rehearse(
    TrialBatch.l0,
    file,
    reply: (_) async {
      stdout.writeln(file.ticket);
      await stdout.flush();
      stdin.readLineSync();
      throw StateError('worker must be killed');
    },
  );
}
