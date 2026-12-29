import 'dart:convert';
import 'dart:io';
import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_agent/src/model.dart' show OfflineDecisionModel;
import 'package:http/http.dart' as http;

const spec = {
  'mode': 'scoped',
  'grant': 'pinned',
  'question': '谁听见声音？',
  'deadline': 9000,
};
const report = {
  'kind': 'observation',
  'text': '风声',
  'evidence': ['v4'],
};
const scope = {
  'root': 'parent',
  'work': 'book',
  'target': 7,
  'permission': 1,
  'candidate': 'A',
};

Future<void> main(List<String> args) async {
  final db = RunLedger.reopen(RunFile.fromTicket(args[0]), () => 10);
  final step = args[1];
  if (step == 'race' || step == 'claim') {
    stdout.writeln('ready');
    stdin.readLineSync();
    try {
      if (step == 'race') {
        db.reserve(args[2], args[2], ['测试消息'], 100);
        stdout.writeln('sent');
      } else {
        stdout.writeln(db.claim(args[2]) ? 'claimed' : 'busy');
      }
    } on Denied catch (e) {
      stdout.writeln(e.reason);
    }
    db.close();
    return;
  }
  final receipt = db.accept('parent', 'spawn', spec);
  final run = receipt['run'];
  if (step != 'created') {
    if (!db.claim(run)) throw StateError('claim');
    if (step == 'unknown') {
      final model = OfflineDecisionModel(
        work: 'book',
        overrides: {'maxOutputTokens': 100},
        respond: (wire) async {
          stdout.writeln(jsonEncode(receipt));
          await stdout.flush();
          await stdin.drain<void>();
          return http.Response('{}', 503);
        },
      );
      await model.decide(
        {'goal': '只读验证'},
        (messages) => db.reserve(run, 'attempt', messages, 100),
        (usage) => db.settle(run, 'attempt', usage),
      );
      return;
    } else {
      db.reserve(run, 'attempt', ['完整模拟消息'], 100);
      db.settle(run, 'attempt', {'inputTokens': 6, 'outputTokens': 2});
      db.finish(run, report);
      if (step == 'received') db.receive('parent', run);
    }
  }
  stdout.writeln(jsonEncode(receipt));
  await stdout.flush();
  await stdin.drain<void>();
}
