import 'dart:async';
import 'dart:io';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import 'support/library_commands.dart';
import 'support/library_server.dart';

class _SlowFixture extends FixtureNovelModel {
  int writes = 0;
  final started = Completer<void>();
  final gate = Completer<void>();

  @override
  Future<ModelDraft> write(
    Json context,
    String instruction, {
    bool edit = false,
  }) async {
    writes++;
    started.complete();
    await gate.future;
    return super.write(context, instruction, edit: edit);
  }
}

void main() {
  const work = 'work-a', id = 'lost-response';
  final request = WorkflowRequest.fromJson({
    'work': work,
    'id': id,
    'revision': 1,
    'kind': 'write',
    'options': {'instruction': '渡口', 'reviews': []},
  });

  late Directory root;
  setUp(() => root = Directory.systemTemp.createTempSync('s4-async-'));
  tearDown(() => root.deleteSync(recursive: true));

  test('异步受理先提交绑定，等待期间只读重放、继续和断连查询不会重复生成', () async {
    final model = _SlowFixture();
    final db = SqliteLibrary.open(root);
    addTearDown(db.close);
    final service = LibraryService(db, model: model);
    await service.executeChange(createWork());
    final accepted = await db.runWorkflow(request, service, asyncRequest: true);
    final run = accepted['runs'].single;
    expect(run['active'], isTrue);
    expect(run['steps'].first['status'], 'waiting');
    // Read via a separate handle, not the writer's uncommitted state.
    final other = sqlite3.open(
      '${root.path}/${SqliteLibrary.fileName}',
      mode: OpenMode.readOnly,
    );
    try {
      expect(other.select('SELECT id FROM creative_runs').single['id'], id);
      expect(
        other.select('SELECT id FROM model_bindings').single['id'],
        run['binding']['id'],
      );
      expect(
        other.select('SELECT role FROM creative_steps').single['role'],
        'write',
      );
    } finally {
      other.dispose();
    }
    await model.started.future;
    for (final q in [
      request,
      WorkflowRequest.fromJson({
        ...request.data,
        'kind': 'resume',
        'options': <String, dynamic>{},
      }),
    ]) {
      final again = await db.runWorkflow(q, service, asyncRequest: true);
      expect(again['runs'].single['active'], true);
    }
    expect(
      db.workflows(work, task: id)['runs'].single['steps'].single['status'],
      'running',
    );
    model.gate.complete();
    for (
      var i = 0;
      i < 100 && db.workflows(work)['runs'].single['active'] == true;
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    final report = db.workflows(work, task: id);
    expect(report['runs'].single['active'], false);
    expect(report['runs'].single['steps'].single['status'], 'completed');
    expect(await db.runWorkflow(request, service, asyncRequest: true), report);
    expect((await db.load()).work(work).proposals, hasLength(1));
    expect(model.writes, 1);
  });

  test('本机 HTTP 异步明确受理，重连后按相同任务读取，旧同步接口仍可查回', () async {
    final server = await LibraryAgentProcess.start(root, fixture: true);
    try {
      await server.execute(createWork());
      expect(
        (await server.request('/v3/workflow?async=bad', body: request.data)).$1,
        400,
      );
      final started = await server.request(
        '/v3/workflow?async=true',
        body: request.data,
      );
      expect(started.$1, 202);
      expect(started.$2['runs'].single['active'], true);
      for (var i = 0; i < 100; i++) {
        final result = (await server.request(
          '/v3/workflow?work=$work&task=$id',
        )).$2;
        if (result['runs'].single['active'] == false) {
          expect(result['runs'].single['proposal'], isNotNull);
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    } finally {
      await server.stop();
    }
    final offline = await LibraryAgentProcess.start(root);
    try {
      final read = await offline.request('/v3/workflow?work=$work&task=$id');
      expect(read.$1, 200);
      expect(read.$2['runs'].single['steps'].single['status'], 'completed');
      final replay = await offline.request('/v3/workflow', body: request.data);
      expect(replay.$1, 200);
      expect(replay.$2, read.$2);
      expect(replay.$2['runs'].single['binding']['attempts'], hasLength(1));
    } finally {
      await offline.stop();
    }
  });
}
