import 'dart:io';
import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';

Never stop() {
  Process.killPid(pid, ProcessSignal.sigkill);
  throw StateError('SIGKILL 未执行');
}

class PausingModel extends FixtureNovelModel implements ChapterExtractor {
  PausingModel(this.at);
  final String at;
  @override
  Future<ModelDraft> write(
    Json context,
    String instruction, {
    bool edit = false,
  }) {
    if (at == 'selection') stop();
    return super.write(context, instruction, edit: edit);
  }

  @override
  Future<RoleResult> performRole(String role, Json input) {
    if (at == 'proposal') stop();
    return super.performRole(role, input);
  }

  @override
  Future<List<Occurrence>> extractChapter(ChapterInput chapter) async {
    if (chapter.number == 2) stop();
    return [];
  }
}

Future<void> main(List<String> args) async {
  final at = args.last;
  final db = SqliteLibrary.open(
    Directory(args.first),
    beforeUpgradeCommit: (_, sql) {
      sql.execute("UPDATE works SET title='半成品'");
      stop();
    },
  );
  final service = LibraryService(db, model: PausingModel(at));
  await db.runWorkflow(
    WorkflowRequest.fromJson({
      'id': 'interrupt',
      'work': 'work-a',
      'kind': at == 'memory' ? 'memory' : 'write',
      'revision': db.revision,
      'options': <String, dynamic>{
        if (at != 'memory') ...{
          'instruction': '登船',
          'reviews': ['style'],
        },
      },
    }),
    service,
  );
  throw StateError('未命中中断点');
}
