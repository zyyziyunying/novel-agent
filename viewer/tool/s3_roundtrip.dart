// From the repository root. Starts isolated no-model and fixture processes.
import 'dart:io';

import 'package:novel_contracts/novel_contracts.dart';
import 'package:novel_workbench/src/library_gateway.dart';

import '../../agent/test/support/library_commands.dart';
import '../../agent/test/support/library_server.dart';

void check(bool pass, String operation) {
  if (!pass) throw StateError(operation);
}

Future<void> main() async {
  final root = Directory('.local/s3')..createSync(recursive: true);
  final dir = root.createTempSync('roundtrip-').absolute;
  const w = 'work-a';
  try {
    for (final stage in ['manual', 'fixture', 'restart']) {
      final server = await LibraryAgentProcess.start(
        dir,
        fixture: stage == 'fixture',
      );
      final g = ScopedGateway(
        endpoint: Uri.parse('http://127.0.0.1:${server.port}'),
        token: server.token,
      );
      try {
        var current = await g.load();
        Future<void> act(String op, Json payload) async {
          final r = current.workspace.revision;
          current = await g.execute(
            command('s3-$r', r, op, payload, target: CommandTarget.work(w)),
          );
        }

        switch (stage) {
          case 'manual':
            current = await g.execute(createWork());
            await act('savePlan', {
              'point': 'p',
              'version': 'p1',
              'title': '来信',
              'actors': ['林舟'],
              'first': 1,
              'last': 1,
              'requires': '',
              'dependencies': [],
              'outcomes': ['林舟拆信。', '揭名'],
            });
            await act('choosePlan', {'version': 'p1'});
            check(
              current.workspace.works.single.chapters.isEmpty,
              'planning created a chapter',
            );
            await act('createChapter', {'chapterId': 'c', 'title': '来信'});
            await act('saveChapter', {'chapterId': 'c', 'body': '林舟拆信。'});
            check((await g.story(w, 1))['covered'] == 0, 'unverified fact');
          case 'fixture':
            await act('rebuildMemory', {});
            final page = await g.story(w, 1);
            check(page['plans'].single['progress'] == 'partial', 'outcome');
            check(page['bound'].single == 'p1', 'pinned plan');
            final b = ChapterNode.fromJson(page['node']).basis;
            b.evidence.single.verify(
              await g.chapter(w, b.chapterId, b.versionId),
            );
            await act('linkOutcome', {
              'version': 'p1',
              'node': b.id,
              'event': 0,
              'outcome': 0,
              'linked': false,
            });
            check(
              (await g.story(w, 1))['plans'].single['progress'] == 'pending',
              'withdraw',
            );
            await act('linkOutcome', {
              'version': 'p1',
              'node': b.id,
              'event': 0,
              'outcome': 0,
              'linked': true,
            });
            await act('archivePlan', {'version': 'p1'});
            await act('saveChapter', {'chapterId': 'c', 'body': '林舟没有拆信。'});
            check((await g.story(w, 1))['node'] == null, 'stale node');
            check(
              (await g.story(w, 1, node: b.id))['plans'].single['progress'] ==
                  'partial',
              'history',
            );
            await act('restoreVersion', {
              'chapterId': 'c',
              'versionId': b.versionId,
            });
            check(current.details[w]!.memory?.id == b.id, 'reuse');
          case 'restart':
            final page = await g.story(w, 1);
            check(
              !current.modelAvailable &&
                  page['covered'] == 1 &&
                  page['history'].length == 1,
              'restart',
            );
            check(
              page['plans'].single['status'] == 'archived',
              'retained history',
            );
        }
        stdout.writeln('S3 $stage OK · r${current.workspace.revision}');
      } finally {
        g.close();
        await server.stop();
      }
    }
  } finally {
    dir.deleteSync(recursive: true);
  }
}
