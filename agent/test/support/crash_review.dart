import 'dart:io';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';

class _PauseStyle extends FixtureNovelModel {
  _PauseStyle(this.db);
  final SqliteLibrary db;

  @override
  Future<RoleResult> performRole(String role, Json input) async {
    if (role != 'style') return super.performRole(role, input);
    for (var i = 0; i < 500; i++) {
      final run = db.workflows('work-a', task: 'draft')['runs'].single;
      if ((run['steps'] as List).any(
        (s) => s['role'] == 'continuity' && s['status'] == 'completed',
      )) {
        stdout.writeln('style-pending');
        await stdout.flush();
        Process.killPid(pid, ProcessSignal.sigkill);
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    throw StateError('未在双审查间中断');
  }
}

Future<void> main(List<String> args) async {
  final db = SqliteLibrary.open(Directory(args.single));
  await db.runWorkflow(
    WorkflowRequest.fromJson({
      'work': 'work-a',
      'id': 'draft',
      'kind': 'write',
      'revision': db.revision,
      'options': {
        'instruction': '展开来客敲门',
        'reviews': ['continuity', 'style'],
      },
    }),
    LibraryService(db, model: _PauseStyle(db)),
  );
}
