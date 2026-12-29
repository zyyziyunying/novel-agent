// Executed with the v0.3.0 package mapping by s3_upgrade.dart, never an author DB.
import 'dart:convert';
import 'dart:io';
import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';

Future<void> main(List<String> args) async {
  final root = Directory(args.first);
  if (!File('${root.parent.path}/synthetic-only').existsSync()) {
    throw StateError('需要隔离演练目录');
  }
  final store = SqliteLibrary.open(root);
  final service = LibraryService(store, model: FixtureNovelModel());
  const work = 'legacy';
  Future<void> act(String id, String operation, Json payload) =>
      service.executeChange(
        LibraryCommand(
          requestId: id,
          expectedRevision: store.revision,
          target: operation == 'createWork'
              ? CommandTarget.catalog()
              : CommandTarget.work(work),
          operation: operation,
          payload: payload,
        ),
      );
  if (args.last == 'create') {
    await act('create', 'createWork', {'id': work, 'title': '旧版渡口'});
    await act('chapter', 'createChapter', {'chapterId': 'c', 'title': '同名'});
    for (final text in ['密封信', '木牌和密封信']) {
      await act('save-$text', 'saveChapter', {
        'chapterId': 'c',
        'body': '林舟持有$text。',
      });
    }
    await act('memory', 'rebuildMemory', {});
    await store.runWorkflow(
      WorkflowRequest.fromJson({
        'id': 'draft',
        'work': work,
        'revision': store.revision,
        'kind': 'write',
        'options': {
          'instruction': '登船',
          'reviews': ['continuity', 'style'],
        },
      }),
      service,
    );
    await act('talk', 'createDiscussion', {
      'id': 'd',
      'chapterId': 'c',
      'title': '假设',
    });
  }
  stdout.writeln(jsonEncode((await store.load()).toJson()));
  if (args.last == 'create') {
    await stdout.flush();
    Process.killPid(pid, ProcessSignal.sigkill);
    await Future<void>.delayed(const Duration(seconds: 5));
  }
  store.close();
}
