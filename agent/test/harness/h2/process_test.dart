import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:novel_agent/src/harness/ledger.dart';
import 'package:test/test.dart';
import 'worker.dart' show scope, spec, report;

Future<Process> start(RunFile file, String boundary, [String? run]) async {
  final code = (await Isolate.resolvePackageUri(
    Uri.parse('package:novel_agent/novel_agent.dart'),
  ))!;
  final p = await Process.start(
    Platform.resolvedExecutable,
    [
      '--disable-dart-dev',
      '--packages=${(await Isolate.packageConfig)!.toFilePath()}',
      code.resolve('../test/harness/h2/worker.dart').toFilePath(),
      file.ticket,
      boundary,
      ?run,
    ],
    includeParentEnvironment: false,
    environment: {'PATH': Platform.environment['PATH']!},
  );
  addTearDown(() => p.kill(ProcessSignal.sigkill));
  p.stderr.transform(utf8.decoder).listen((s) => stderr.write(s));
  return p;
}

void main() {
  for (final point in ['created', 'unknown', 'reported', 'received']) {
    test('SIGKILL $point 只补缺失的本地步骤', () async {
      final file = RunFile.create();
      RunLedger.create(scope: scope, now: () => 10, file: file).close();
      final worker = await start(file, point);
      final receipt = jsonDecode(
        await worker.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .first,
      );
      expect(worker.kill(ProcessSignal.sigkill), isTrue);
      expect(await worker.exitCode, -9);
      final ledger = RunLedger.reopen(file, () => 10);
      addTearDown(ledger.close);
      expect(ledger.accept('parent', 'spawn', spec), receipt);
      expect(ledger.jobs, hasLength(1));
      final run = receipt['run'];
      if (point == 'created') {
        expect(ledger.charges, isEmpty);
        expect(ledger.jobs.single['state'], 'ready');
        return;
      }
      if (point == 'unknown') {
        expect(ledger.charges.single['status'], 'unknown');
        expect(ledger.claim(run), isFalse);
        expect(ledger.pending, isEmpty);
        return;
      }
      expect(ledger.pending, [run]);
      expect(ledger.receive('parent', run), isTrue);
      ledger.ack('parent', run);
      expect(ledger.consume('parent', run), report);
      expect(ledger.consume('parent', run), isNull);
      expect(ledger.pending, isEmpty);
      expect(ledger.events.where((e) => e['kind'] == 'received'), hasLength(1));
      expect(ledger.charges, hasLength(1));
      expect(ledger.charges.single['status'], 'settled');
    });
  }

  test('真实进程同时抢占一个执行权和最后一笔子额度', () async {
    final file = RunFile.create();
    final db = RunLedger.create(
      file: file,
      scope: scope,
      now: () => 10,
      limits: const Limits(requests: 2),
    );
    addTearDown(db.close);
    final a = db.accept('parent', 'a', spec)['run'] as String;
    final b = db.accept('parent', 'b', spec)['run'] as String;
    Future<List<String>> race(String op, List<String> runs) async {
      final children = await Future.wait([
        for (final r in runs) start(file, op, r),
      ]);
      final readers = [
        for (final c in children)
          StreamIterator(
            c.stdout.transform(utf8.decoder).transform(const LineSplitter()),
          ),
      ];
      for (final reader in readers) {
        expect(await reader.moveNext(), isTrue);
        expect(reader.current, 'ready');
      }
      for (final c in children) {
        c.stdin.writeln('go');
      }
      final results = <String>[];
      for (final reader in readers) {
        expect(await reader.moveNext(), isTrue);
        results.add(reader.current);
        await reader.cancel();
      }
      for (final c in children) {
        expect(await c.exitCode, 0);
      }
      return results;
    }

    expect(await race('claim', [a, a]), unorderedEquals(['claimed', 'busy']));
    expect(db.claim(b), isTrue);
    expect(
      await race('race', [a, b]),
      unorderedEquals(['sent', 'requestLimit']),
    );
    expect(db.charges.single['status'], 'unknown');
    expect(await race('race', [b, a]), ['requestLimit', 'requestLimit']);
    db.reserve('parent', 'closing', ['核对'], 50);
    expect(db.charges, hasLength(2));
    db.invalidate('revoked');
    final reopened = RunLedger.reopen(file, () => 10);
    addTearDown(reopened.close);
    expect(reopened.valid(a), isFalse);
    expect(reopened.valid(b), isFalse);
  }, timeout: const Timeout(Duration(seconds: 60)));
}
