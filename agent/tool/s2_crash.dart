// SIGKILL the real SQLite writer at deterministic request boundaries.
// No server port, model or user data. The parent observes the response on stdout.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';

import '../test/support/library_commands.dart';

void check(bool state) {
  if (!state) throw StateError('S2 crash assertion failed');
}

Never crash() {
  Process.killPid(pid, ProcessSignal.sigkill);
  throw StateError('SIGKILL failed');
}

Future<void> child(Directory root, String stage) async {
  final db = SqliteLibrary.open(
    root,
    onOpen: (db) {
      if (stage == 'during') {
        db.createFunction(
          functionName: 'interrupt_write',
          directOnly: false,
          function: (_) => crash(),
        );
        db.execute(
          'CREATE TEMP TRIGGER interrupt BEFORE INSERT ON receipts BEGIN SELECT interrupt_write(); END',
        );
      }
    },
  );
  final service = LibraryService(db);
  await service.initialize();
  final c = command('save', 2, 'saveChapter', {
    'chapterId': 'c',
    'body': '未拆信',
  }, target: CommandTarget.work('work-a'));
  if (stage == 'before') crash();
  final ack = await service.executeChange(c);
  if (stage == 'committed') crash();
  stdout.writeln(
    jsonEncode({'reused': ack['reused'], 'revision': db.revision}),
  );
  if (stage == 'received') stdin.readLineSync();
  db.close();
}

Future<void> main(List<String> args) async {
  if (args.isNotEmpty) return child(Directory(args.first), args.last);
  final config = (await Isolate.packageConfig)!.toFilePath();
  final base = Directory('.local/s2')..createSync(recursive: true);
  final texts = items(
    jsonDecode(File('${base.path}/texts.json').readAsStringSync()),
    (e) => readText((e as List).first),
  );
  check(texts.length == 1000);
  final source = LibraryWorkspace(
    revision: 2,
    libraries: [],
    receipts: {},
    works: [
      NovelWork(
        id: 'work-a',
        title: '来信',
        knowledgeLinks: [],
        discussions: [],
        memories: [],
        proposals: [],
        chapters: [
          for (final (i, body) in texts.indexed)
            Chapter(
              id: i == 0 ? 'c' : 'c$i',
              number: i + 1,
              title: '来信',
              head: 'v1',
              versions: [TextVersion(id: 'v1', body: body)],
            ),
        ],
      ),
    ],
  );
  for (final stage in ['before', 'during', 'committed', 'received']) {
    final root = base.createTempSync('crash-');
    try {
      File(
        '${root.path}/library-workspace.json',
      ).writeAsStringSync(jsonEncode(source.toJson()));
      SqliteLibrary.open(root).close();
      final elapsed = <double>[];
      for (final step in [stage, 'retry', 'again']) {
        final timer = Stopwatch()..start();
        final process = await Process.start(Platform.resolvedExecutable, [
          '--disable-dart-dev',
          '--packages=$config',
          Platform.script.toFilePath(),
          root.path,
          step,
        ]);
        final errors = process.stderr.transform(utf8.decoder).join();
        final output = process.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .map((line) {
              if (step == 'received') {
                check(jsonDecode(line)['revision'] == 3);
                process.kill(ProcessSignal.sigkill);
              }
              return line;
            })
            .toList();
        final code = await process.exitCode.timeout(
          const Duration(seconds: 30),
          onTimeout: () {
            process.kill(ProcessSignal.sigkill);
            throw StateError('timeout');
          },
        );
        final lines = await output;
        check((await errors).isEmpty);
        check(code == (step == stage ? -9 : 0));
        final saved = stage == 'committed' || stage == 'received';
        if (step != stage || step == 'received') {
          final ack = jsonDecode(lines.single);
          check(
            ack['revision'] == 3 &&
                ack['reused'] == (step == 'again' || step == 'retry' && saved),
          );
        } else {
          check(lines.isEmpty);
        }
        if (step != stage) {
          elapsed.add(timer.elapsedMicroseconds / 1000);
          check(elapsed.last <= 5000);
        }
        final reader = SqliteLibrary.open(root);
        final view = await reader.load();
        final chapters = view.works.single.chapters;
        final chapter = chapters.first;
        check(chapters.length == 1000 && chapters.last.body == texts.last);
        final committed = step != stage || saved;
        check(
          view.revision == (committed ? 3 : 2) &&
              chapter.body == (committed ? '未拆信' : texts.first) &&
              chapter.versions.length == (committed ? 2 : 1) &&
              view.receipts.containsKey('save') == committed,
        );
        reader.close();
        final sql = sqlite3.open('${root.path}/${SqliteLibrary.fileName}');
        check(
          sql.select("SELECT 1 FROM tasks WHERE status='pending'").length ==
                  1 &&
              sql.select('SELECT 1 FROM tasks WHERE revision=3').length ==
                  (committed ? 1 : 0) &&
              sql.select('PRAGMA foreign_key_check').isEmpty,
        );
        sql.dispose();
      }
      stdout.writeln(
        jsonEncode({'n': 1000, 'stage': stage, 'restartAndRetryMs': elapsed}),
      );
    } finally {
      root.deleteSync(recursive: true);
    }
  }
}
