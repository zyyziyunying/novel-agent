// Synthetic loopback-only entry. Never consult vendor or data-directory settings.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:genkit/genkit.dart';
import 'package:genkit/io.dart';
import 'package:novel_agent/novel_agent.dart';
import 'package:novel_agent/src/local_http.dart';
import 'package:novel_agent/src/harness/author_fixture.dart';
import 'package:novel_contracts/novel_contracts.dart';

Future<void> seedLab(SqliteLibrary db) async {
  final service = LibraryService(db);
  Future<void> change(String op, Json data, {String? work}) async {
    await service.executeChange(
      LibraryCommand(
        requestId: 'seed-${db.revision}',
        expectedRevision: db.revision,
        target: work == null
            ? CommandTarget.catalog()
            : CommandTarget.work(work),
        operation: op,
        payload: data,
      ),
    );
  }

  for (final work in ['door', 'ferry']) {
    await change('createWork', {
      'id': work,
      'title': work == 'door' ? '门口戏' : '渡口来信',
    });
    final chapters = work == 'door'
        ? ['两短一长，只有哥哥这么敲门。', '🌙夜深。门外响起两短一长。阿澄屏住呼吸。', '远处传来一声汽笛。']
        : ['林舟在渡口收下密封的信。'];
    for (final (i, text) in chapters.indexed) {
      final ch = 'ch-$i';
      await change('createChapter', {
        'chapterId': ch,
        'title': i == 1 ? '门外' : '来客',
      }, work: work);
      await change('saveChapter', {'chapterId': ch, 'body': text}, work: work);
    }
  }
}

Future<void> main(List<String> args) async {
  final site = args.isEmpty
      ? AuthorSite.create()
      : AuthorSite.fromTicket(args.single);
  // Optional latency for exercising stop and revocation in the same dialog.
  final delay = int.parse(
    Platform.environment['H5_DELAY_MS'] ?? '0',
  ).clamp(0, 3000);
  final db = site.open(
    fixture: (input) async {
      if (delay > 0) await Future<void>.delayed(Duration(milliseconds: delay));
      return authorFixture(input);
    },
  );
  if (args.isEmpty) await seedLab(db);
  final service = LibraryService(
    db,
    model: args.isEmpty ? FixtureNovelModel() : null,
  );
  await service.initialize();
  final router = GenkitRouter()
    ..addAction(LibraryRuntime(Genkit(isDevEnv: false), service).action);
  final token = base64UrlEncode(
    List.generate(32, (_) => Random.secure().nextInt(256)),
  );
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  stdout.writeln('http://127.0.0.1:${server.port}');
  stdout.writeln(token);
  stdout.writeln(site.ticket);
  final origin =
      Platform.environment['NOVEL_VIEWER_ORIGIN'] ?? 'http://localhost:4300';
  for (final sig in [ProcessSignal.sigint, ProcessSignal.sigterm]) {
    sig.watch().listen((_) async {
      await server.close(force: true);
      db.close();
      exit(0);
    });
  }
  await for (final r in server) {
    unawaited(
      handleLocalRequest(
        r,
        router: router,
        scoped: (req) => handleScoped(req, db, service),
        snapshot: service.snapshot,
        snapshotPath: '/libraryWorkspace',
        origin: origin,
        token: token,
      ),
    );
  }
}
