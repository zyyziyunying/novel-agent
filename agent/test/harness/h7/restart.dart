// Standalone synthetic SIGKILL replay. The child accepts only a fresh site
// ticket, never a filesystem path, a model argument or a provider endpoint.
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_agent/src/harness/protocol.dart' show digest;
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';
import '../h2/scenario.dart' show spawn, waitFor;
import '../h4/transactions_test.dart' show seed, w, original;
import 'checkpoint_test.dart'
    show ref, step, goal, ask, report, replace, register, accept;

const points = [
  'control',
  'beforeReserve',
  'reserve',
  'inFlight',
  'event/settle',
  'journal/settle',
  'reported',
  'received',
  'consumed',
  'waiting',
  'draft',
  'correctBefore',
  'correctAfter',
  'acceptBefore',
  'acceptDuring',
  'acceptAfter',
];
Never die() {
  Process.killPid(pid, ProcessSignal.sigkill);
  throw StateError('SIGKILL failed');
}

void check(bool ok, String message) {
  if (!ok) throw StateError(message);
}

class Replay {
  Replay(this.site, this.point);
  final AuthorSite site;
  final String point;
  late SqliteLibrary db;
  late Database sql;
  String stage = '';
  int dispatches = 0;
  File get trace => File('.local/${site.token}/dispatch.log');
  void open({bool worker = false}) {
    db = site.open(
      onOpen: (d) => sql = d,
      boundary: (kind) {
        if (!worker) return;
        if (stage == 'read' && point == kind ||
            stage == 'child' &&
                (point == 'reported' && kind == 'settle' ||
                    point == 'received' && kind == 'received') ||
            stage == 'wait' &&
                point == 'consumed' &&
                kind == 'journal/settle' ||
            stage == 'ask' && point == 'waiting' && kind == 'settle' ||
            stage == 'draft' &&
                point == 'draft' &&
                kind == 'link' &&
                sql
                    .select("SELECT 1 FROM sessions WHERE state='done'")
                    .isNotEmpty) {
          die();
        }
      },
      fixture: (j) async {
        dispatches++;
        trace.writeAsStringSync('$stage\n', mode: FileMode.append, flush: true);
        if (worker && point == 'inFlight') die();
        final List h = j['history'];
        return switch (stage) {
          'read' => {
            'kind': 'tool',
            'name': 'read',
            'args': j['catalog'].first,
          },
          'spawn' => spawn('independent', blind: true)..['args']['until'] = 2,
          'child' => report(),
          'wait' => waitFor('r1'),
          'ask' => ask(),
          'draft' => {
            ...replace([h.first['observation']['matches'].single['ref']]),
            'uses': [
              {'run': 'r1', 'adopt': true, 'reason': '保留动静'},
            ],
          },
          _ => throw StateError('unexpected dispatch'),
        };
      },
    );
  }

  Json status() => db.checkpointStatus(ref);
  Future<void> finish() async {
    while (true) {
      final s = status();
      if (s['phase'] == 'done') return;
      if (s['phase'] == 'waiting') {
        await step(db, reply: '保留风声');
        continue;
      }
      check(s['phase'] == 'ready', 'cannot advance $s');
      stage = const [
        'read',
        'spawn',
        'child',
        'wait',
        'ask',
        'draft',
      ][s['attempts']];
      await step(db, run: stage == 'child' ? 'r1' : 'lead');
    }
  }

  Future<void> begin() async {
    open(worker: true);
    await seed(db);
    await db.author(goal(db));
    if (point == 'control') die();
    await finish();
    if (point.startsWith('correct')) {
      if (point == 'correctBefore') crashAt('control_results');
      await db.author(
        goal(db, op: 'correct', id: 'change', fields: {'text': '改为核对船期'}),
      );
      die();
    }
    final reg = await register(db);
    if (point == 'acceptBefore') die();
    if (point == 'acceptDuring') crashAt('author_results');
    await LibraryService(db).executeChange(accept(8, reg['proposal']));
    if (point == 'acceptAfter') die();
    check(point == 'controlRun', 'missed boundary $point');
  }

  void crashAt(String table) {
    sql.createFunction(
      functionName: 'interrupt_tx',
      directOnly: false,
      function: (_) => die(),
    );
    sql.execute(
      'CREATE TEMP TRIGGER interrupt BEFORE INSERT ON $table BEGIN SELECT interrupt_tx();END',
    );
  }
}

late final String scriptPath, config;
Future<void> worker(AuthorSite site, String point) async {
  final child = await Process.start(Platform.resolvedExecutable, [
    '--disable-dart-dev',
    '--packages=$config',
    scriptPath,
    site.ticket,
    point,
  ]);
  final errors = child.stderr.transform(utf8.decoder).join();
  final out = child.stdout.transform(utf8.decoder).join();
  final code = await child.exitCode.timeout(
    const Duration(seconds: 30),
    onTimeout: () {
      child.kill(ProcessSignal.sigkill);
      throw StateError('child timeout');
    },
  );
  check(code == -9, '$point exit $code ${await errors} ${await out}');
}

Future<Json> replay(String point) async {
  final site = AuthorSite.create(checkpoints: true);
  final r = Replay(site, point);
  if (point == 'controlRun') {
    await r.begin();
    r.db.close();
    r.dispatches = 0;
  } else {
    await worker(site, point);
  }
  final watch = Stopwatch()..start();
  r.open();
  final db = r.db;
  try {
    final first = r.status();
    final before = db.revision;
    final token = first['token'];
    Json summary() => {
      'point': point,
      'revision': before,
      'phase': first['phase'],
      'ahead': first['cursor'] - first['linked'],
      'held': first['budget']['held'],
      'reopenUs': watch.elapsedMicroseconds,
    };
    check(
      r.dispatches == 0 && digest(first) == digest(r.status()),
      'restart changed state',
    );
    if (['inFlight', 'event/settle'].contains(point)) {
      try {
        db.restoreCheckpoint(ref, request: 'recover', token: token);
        throw StateError('unknown recovered');
      } on LibraryFailure catch (e) {
        check(e.code == 'unknown', e.code);
      }
      check(
        first['budget']['held'] > 2048 &&
            first['budget']['requests'] == 9 &&
            r.dispatches == 0 &&
            r.trace.readAsLinesSync().length == 1,
        'unknown not retained',
      );
      return {...summary(), 'result': 'blocked', 'calls': 1};
    }
    if (point == 'correctAfter') {
      check(
        first['blocked'] == 'draft_conflict',
        'correct did not fence original',
      );
      check(db.authorView(w)['goals'].single['target'] == 2, 'missing target');
      check(
        db.authorView(w)['goals'].single['drafts'].single['valid'] == false,
        'stale draft',
      );
      return {
        ...summary(),
        'result': 'superseded',
        'calls': r.trace.readAsLinesSync().length,
      };
    }
    if (first['phase'] != 'done' || first['linked'] != first['cursor']) {
      Json recover() =>
          db.restoreCheckpoint(ref, request: 'recover', token: token);
      final restored = recover();
      check(
        digest(recover()) == digest(restored) && r.dispatches == 0,
        'restore replay',
      );
      final current = r.status();
      check(
        current['budget']['held'] == 0 &&
            current['budget']['requests'] == 10 - first['attempts'],
        'quota mismatch',
      );
      check(current['cursor'] == current['linked'], 'unlinked');
      if (point == 'reported' || point == 'received') {
        check(current['jobs']['r1'] == 'received', 'report lost');
      }
      if (point == 'consumed') {
        check(current['consumed'].single == 'r1', 'repeat consumption');
      }
    }
    watch.stop();
    final result = summary();
    check(db.revision == before, 'recovery changed work revision');
    await r.finish();
    final status = r.status();
    final g = db.authorView(w)['goals'].single;
    final draft = g['drafts'].single;
    final reg = before >= 8 ? db.authorResult(w, 'reg')! : await register(db);
    final cmd = accept(8, reg['proposal']);
    if (point == 'acceptAfter') {
      check(db.revision == 9, 'accepted receipt lost');
    }
    if (point == 'acceptBefore' || point == 'acceptDuring') {
      check(db.revision == 8, 'rolled back mutation persisted');
    }
    await LibraryService(db).executeChange(cmd);
    await LibraryService(db).executeChange(cmd);
    final saved = (await db.load()).work(w).chapters[1].body;
    check(
      db.revision == 9 && saved == original.replaceRange(2, 11, '她等着。'),
      'duplicate author write',
    );
    final trace = r.trace.readAsLinesSync();
    check(
      trace.join(',') == 'read,spawn,child,wait,ask,draft',
      'duplicate dispatch $trace',
    );
    check(
      status['consumed'].length == 1 && status['attempts'] == 6,
      'duplicate consumption',
    );
    return {
      ...result,
      'result': status['phase'],
      'calls': trace.length,
      'used': status['consumed'],
      'refs': status['refs'],
      'jobs': status['jobs'],
      'budget': status['budget'],
      'revisionAfter': db.revision,
      'evidence': digest([
        draft['cited'],
        draft['reports'],
        draft['sources'],
        saved,
      ]),
    };
  } finally {
    db.close();
  }
}

Future<void> main(List<String> args) async {
  if (args.isNotEmpty) {
    final [ticket, point] = args;
    check(points.contains(point), 'unknown boundary');
    await Replay(AuthorSite.fromTicket(ticket), point).begin();
    return;
  }
  scriptPath = Platform.script.toFilePath();
  config = (await Isolate.packageConfig)!.toFilePath();
  final cwd = Directory.current;
  final scratch = (Directory(
    '.local',
  )..createSync()).createTempSync('h74-replay-').absolute;
  try {
    Directory.current = scratch;
    for (final p in ['controlRun', ...points]) {
      stdout.writeln(jsonEncode(await replay(p)));
    }
  } finally {
    Directory.current = cwd;
    scratch.deleteSync(recursive: true);
  }
}
