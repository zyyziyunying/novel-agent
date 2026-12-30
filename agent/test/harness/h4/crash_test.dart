import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'transactions_test.dart' show seed, w, original;

Future<int> child(AuthorSite site, String stage, String operation) async {
  final config = (await Isolate.packageConfig)!.toFilePath();
  final timer = Stopwatch()..start();
  final process = await Process.start(Platform.resolvedExecutable, [
    '--disable-dart-dev',
    '--packages=$config',
    'agent/test/harness/h4/crash.dart',
    site.ticket,
    stage,
    operation,
  ]);
  final errors = process.stderr.transform(utf8.decoder).join();
  final lines = process.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .map((line) {
        final rev = jsonDecode(line)['revision'];
        if (stage == 'received') process.kill(ProcessSignal.sigkill);
        return rev;
      })
      .toList();
  final status = await process.exitCode.timeout(
    const Duration(seconds: 30),
    onTimeout: () {
      process.kill(ProcessSignal.sigkill);
      return -1;
    },
  );
  expect(await errors, isEmpty);
  final retry = stage == 'retry' && operation != 'controls';
  expect(status, retry ? 0 : -9);
  expect(
    await lines,
    retry || stage == 'received' ? [operation == 'register' ? 8 : 9] : [],
  );
  return timer.elapsedMilliseconds;
}

void main() {
  for (final phase in ['beforePublish', 'published']) {
    test('首次建库 $phase 强杀，未发布目录不可见，已发布库完整', () async {
      final root = Directory('.local')..createSync();
      final dir = root.createTempSync('h4-create-');
      final config = (await Isolate.packageConfig)!.toFilePath();
      final result = await Process.run(Platform.resolvedExecutable, [
        '--disable-dart-dev',
        '--packages=$config',
        File('agent/test/harness/h4/crash.dart').absolute.path,
        '-',
        phase,
        'publish',
      ], workingDirectory: dir.path);
      expect(result.exitCode, -9, reason: result.stderr.toString());
      final synthetic = Directory(
        '${dir.path}/.local',
      ).listSync().whereType<Directory>().single;
      final file = File('${synthetic.path}/${SqliteLibrary.fileName}');
      expect(file.existsSync(), phase == 'published');
      if (file.existsSync()) {
        final read = sqlite3.open(file.path, mode: OpenMode.readOnly);
        try {
          expect(read.userVersion, 6);
          expect(
            read.select('PRAGMA integrity_check').single.values.first,
            'ok',
          );
          expect(read.select('SELECT * FROM goals'), isEmpty);
        } finally {
          read.dispose();
        }
      }
    });
  }
  for (final op in ['register', 'accept']) {
    for (final stage in ['before', 'during', 'committed', 'received']) {
      test('$op / $stage 真实进程中断，重启原号重放', () async {
        final site = AuthorSite.create();
        final db = site.open();
        await seed(db);
        await db.author(
          AuthorRequest.fromJson({
            'id': 'g',
            'work': w,
            'op': 'start',
            'revision': 7,
            'chapter': 'c2',
            'version': 'version-5',
            'start': 2,
            'end': 11,
            'text': '只缩句',
          }),
        );
        db.close();
        if (op == 'accept') await child(site, 'retry', 'register');
        await child(site, stage, op);
        final initial = op == 'register' ? 7 : 8;
        final before = site.open();
        final committed = ['committed', 'received'].contains(stage);
        expect(before.revision, initial + (committed ? 1 : 0));
        expect(before.receipt(op) != null, committed);
        before.close();
        for (var i = 0; i < 2; i++) {
          final ms = await child(site, 'retry', op);
          print('$op $stage retry $i = $ms ms');
          expect(ms, lessThanOrEqualTo(5000));
          final current = site.open();
          try {
            final work = (await current.load()).work(w);
            expect(current.revision, initial + 1);
            expect(work.proposals.length, 1);
            expect(
              work.chapters[1].body,
              op == 'register'
                  ? original
                  : original.replaceRange(2, 11, '门响了。'),
            );
            expect(
              current.authorView(w)['goals'].single['sessions'],
              hasLength(1),
            );
          } finally {
            current.close();
          }
        }
      }, timeout: const Timeout(Duration(minutes: 2)));
    }
  }
  test('备份中强杀不改源库，停服后可另建备份', () async {
    final site = AuthorSite.create();
    final db = site.open();
    await seed(db);
    db.close();
    await child(site, 'backup', 'register');
    final check = site.backup().restore().open();
    expect(check.revision, 7);
    check.close();
  });
}
