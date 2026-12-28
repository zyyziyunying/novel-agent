import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import 'support/library_commands.dart';
import 'support/library_server.dart';

void main() {
  test('真实进程在第 2 章提取中被终止，重启复用首章并支持按时点查证据', () async {
    final root = await Directory.systemTemp.createTemp('s3-worker-');
    addTearDown(() => root.delete(recursive: true));
    final dir = Directory('${root.path}/data');
    final store = SqliteLibrary.open(dir);
    final init = LibraryService(store);
    await init.executeChange(createWork());
    final target = CommandTarget.work('work-a');
    for (final i in [1, 2]) {
      await init.executeChange(
        command('new-$i', store.revision, 'createChapter', {
          'chapterId': 'c$i',
          'title': '来信',
        }, target: target),
      );
      await init.executeChange(
        command('save-$i', store.revision, 'saveChapter', {
          'chapterId': 'c$i',
          'body': '正文$i',
        }, target: target),
      );
    }
    final original = command(
      'build',
      store.revision,
      'rebuildMemory',
      {},
      target: target,
    );
    store.close();
    final uri = (await Isolate.resolvePackageUri(
      Uri.parse('package:novel_agent/novel_agent.dart'),
    ))!;
    final child = await Process.start(Platform.resolvedExecutable, [
      '--disable-dart-dev',
      '--packages=${(await Isolate.packageConfig)!.toFilePath()}',
      uri.resolve('../test/support/crash_memory.dart').toFilePath(),
      dir.path,
      jsonEncode(original.toJson()),
    ]);
    addTearDown(() {
      child.kill(ProcessSignal.sigkill);
    });
    final errors = child.stderr.transform(utf8.decoder).join();
    expect(
      await child.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first
          .timeout(const Duration(seconds: 12)),
      'extracting-2',
    );
    child.kill(ProcessSignal.sigkill);
    expect(await child.exitCode, -9);
    expect(await errors, isEmpty);
    final agent = await LibraryAgentProcess.start(root, fixture: true);
    addTearDown(agent.stop);
    Future<Json> read(int i) async =>
        (await agent.request('/v3/story?work=work-a&number=$i')).$2;
    final first = await read(1);
    expect(first['covered'], 1);
    expect(first['status'], 'interrupted');
    expect((await read(2))['node'], isNull);
    final ack = await agent.request('/v3/action', body: original.toV3());
    expect(ack.$1, 200);
    expect((await read(1))['node'], first['node']);
    expect((await read(1))['history'], hasLength(1));
    expect((await read(2))['node']['events'].single['evidence']['text'], '正文2');
    expect((await agent.execute(original))['reused'], true);
    expect((await read(2))['history'], hasLength(1));
  }, timeout: const Timeout(Duration(seconds: 35)));
}
