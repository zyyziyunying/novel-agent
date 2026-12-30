// Child process only. All paths are allocated by the synthetic parent.
import 'dart:convert';
import 'dart:io';
import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';

Never die() {
  Process.killPid(pid, ProcessSignal.sigkill);
  throw StateError('无法终止测试进程');
}

Future<void> main(List<String> args) async {
  final [ticket, stage, operation] = args;
  if (operation == 'publish') {
    AuthorSite.create(
      checkpoint: (point) {
        if (point == stage) die();
      },
    );
    return;
  }
  final site = AuthorSite.fromTicket(ticket);
  if (stage == 'backup') {
    site.backup(checkpoint: (_) => die());
    return;
  }
  if (operation == 'controls') {
    late SqliteLibrary db;
    AuthorRequest request(String op, String id) => AuthorRequest.fromJson({
      'op': op,
      'id': id,
      'work': 'work-a',
      'revision': 7,
      if (op == 'start') ...{
        'chapter': 'c2',
        'version': 'version-5',
        'start': 2,
        'end': 11,
        'text': '先问',
      } else ...{
        'root': 'g',
        'control': 1,
        'session': 'g',
        if (op == 'wake') 'text': '保留节奏',
      },
    });
    void interrupt(String marker) {
      if (marker == 'committed') die();
    }

    db = site.open(
      fixture: (j) async {
        if (stage == 'wake') return {'kind': 'ask', 'text': '要留什么？'};
        // The first attempt has been reserved but no usage has returned.
        await db.author(request(stage, 'control'), checkpoint: interrupt);
        throw StateError('unreachable');
      },
    );
    await db.author(
      request('start', 'g'),
      checkpoint: stage == 'start' ? interrupt : null,
    );
    await db.author(request('wake', 'control'), checkpoint: interrupt);
    throw StateError('expected interruption');
  }
  final store = site.open(
    onOpen: (db) {
      if (stage == 'during') {
        db.createFunction(
          functionName: 'interrupt_write',
          directOnly: false,
          function: (_) => die(),
        );
        db.execute(
          'CREATE TEMP TRIGGER interrupt BEFORE INSERT ON author_results BEGIN SELECT interrupt_write(); END',
        );
      }
    },
  );
  if (stage == 'before') die();
  if (operation == 'register') {
    final draft = store.authorView('work-a')['goals'].single['drafts'].first;
    await store.author(
      AuthorRequest.fromJson({
        'op': 'register',
        'id': 'register',
        'work': 'work-a',
        'root': 'g',
        'revision': 7,
        'control': 1,
        'round': 1,
        'draft': draft['id'],
      }),
    );
  } else {
    await LibraryService(store).executeChange(
      LibraryCommand(
        requestId: 'accept',
        expectedRevision: 8,
        target: CommandTarget.work('work-a'),
        operation: 'acceptProposal',
        payload: {'proposalId': 'proposal-8'},
      ),
    );
  }
  if (stage == 'committed') die();
  stdout.writeln(jsonEncode({'revision': store.revision}));
  await stdout.flush();
  if (stage == 'received') stdin.readLineSync();
  store.close();
}
