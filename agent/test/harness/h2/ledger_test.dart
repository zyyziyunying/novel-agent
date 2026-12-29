import 'dart:io';

import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';
import 'worker.dart' show scope, spec, report;

Matcher denied(String reason) =>
    throwsA(isA<Denied>().having((e) => e.reason, 'reason', reason));
RunLedger tree({Limits limits = const Limits(), int Function()? now}) {
  final ledger = RunLedger.create(
    scope: scope,
    now: now ?? () => 1,
    limits: limits,
  );
  addTearDown(ledger.close);
  return ledger;
}

String begin(RunLedger db, [String key = 'create']) {
  final run = db.accept('parent', key, spec)['run'] as String;
  expect(db.claim(run), isTrue);
  return run;
}

void main() {
  for (final change in ['target8', 'revoked', 'candidateB']) {
    for (final window in ['beforeDelivery', 'afterReceive', 'beforeUse']) {
      test('$change / $window 旧报告仅留历史', () {
        final db = tree();
        final run = begin(db);
        db.finish(run, report);
        if (window == 'beforeDelivery') db.invalidate(change);
        expect(db.receive('parent', run), window != 'beforeDelivery');
        if (window == 'afterReceive') db.invalidate(change);
        db.ack('parent', run);
        if (window == 'beforeUse') db.invalidate(change);
        expect(db.consume('parent', run), isNull);
        expect(db.events.where((e) => e['kind'] == 'report'), hasLength(1));
        expect(db.events.where((e) => e['kind'] == 'consumed'), isEmpty);
        expect(db.scope, scope);
      });
    }
  }
  test('创建、补充、追问和报告去重，禁止跨树与同号换内容', () {
    final db = tree();
    final task = db.accept('parent', 'a', spec);
    final run = task['run'];
    expect(db.accept('parent', 'a', spec), task);
    expect(
      () => db.accept('parent', 'a', {...spec, 'question': '变了'}),
      denied('conflict'),
    );
    expect(() => db.accept(task['session'], 'b', spec), denied('notParent'));
    expect(() => db.cancel('parent', 'x', 'other'), denied('foreignTask'));
    db.claim(run);
    db.progress(run, {'percent': 80});
    expect(db.pending, isEmpty);
    db.finish(run, report);
    db.finish(run, report);
    expect(() => db.finish(run, {'kind': 'candidate'}), denied('conflict'));
    expect(() => db.receive('other', run), denied('notParent'));
    final idle = db.send('parent', 'note', run, {'ref': 'ok'});
    expect(idle['active'], false);
    expect(db.send('parent', 'note', run, {'ref': 'ok'}), idle);
    expect(
      () => db.send('parent', 'note', run, {'ref': 'other'}),
      denied('conflict'),
    );
    expect(
      () =>
          db.accept('parent', 'f', {...spec, 'grant': 'other'}, previous: run),
      denied('incompatible'),
    );
    Json follow() =>
        db.accept('parent', 'f', {...spec, 'question': '查时点'}, previous: run);
    final more = follow();
    expect(follow(), more);
    expect(more['session'], task['session']);
    expect(more['attempt'], 1);
    expect(more['turn'], 2);
    expect(db.jobs, hasLength(2));
  });
  test('迟到执行只能结算，不污染新尝试；成功退出缺报告不算观察', () {
    final db = tree();
    final old = begin(db);
    db.reserve(old, 'old-attempt', ['a'], 80);
    expect(
      () => db.accept(
        'parent',
        'b',
        {...spec, 'question': '不同'},
        previous: old,
        retry: true,
      ),
      denied('changedRetry'),
    );
    final next = db.accept(
      'parent',
      'b',
      spec,
      previous: old,
      retry: true,
    )['run'];
    expect(db.claim(next), isTrue);
    db.finish(old, report);
    db.settle(old, 'old-attempt', {'inputTokens': 3, 'outputTokens': 2});
    expect(db.charges.single['cost'], 5);
    expect(() => db.settle(old, 'old-attempt', {}), denied('alreadySettled'));
    expect(db.receive('parent', old), isFalse);
    expect(db.consume('parent', old), isNull);
    db.finish(next, null);
    db.receive('parent', next);
    expect(db.consume('parent', next), {'kind': 'missing'});
  });
  test('预留含工具描述和历史，结算按实际返还，超时未知不释放，主创保留输入和金额', () {
    final db = tree(
      limits: const Limits(
        requests: 3,
        input: 600,
        output: 300,
        amount: 800,
        keepInput: 200,
        keepOutput: 100,
      ),
    );
    final run = begin(db);
    expect(
      () => db.reserve(run, 'a', [
        {
          'history': 'A' * 500,
          'tools': ['reader'],
        },
      ], 100),
      denied('inputLimit'),
    );
    db.reserve(run, 'a', ['A' * 80], 100);
    db.settle(run, 'a', {'inputTokens': 20, 'outputTokens': 10});
    db.reserve(run, 'b', ['B' * 20], 90);
    db.settle(run, 'b', {});
    expect(db.charges.map((r) => r['status']), ['settled', 'unknown']);
    expect(() => db.reserve(run, 'c', ['c'], 10), denied('requestLimit'));
    db.reserve('parent', 'end', ['d'], 100);
    expect(db.charges, hasLength(3));
    expect(db.charges.first['cost'], 30);
  });
  for (final (limits, reason) in [
    (const Limits(amount: 10), 'amountLimit'),
    (const Limits(rate: null), 'unknownPrice'),
    (const Limits(output: 100), 'outputLimit'),
    (const Limits(childRequests: 0), 'requestLimit'),
  ]) {
    test('$reason 零派发', () {
      final db = tree(limits: limits);
      final run = begin(db);
      expect(() => db.reserve(run, 'c', ['message'], 100), denied(reason));
      expect(db.charges, isEmpty);
    });
  }
  test('并行位置可归还，累计任务与工具不返还，期限和深度独立限制', () {
    var time = 0;
    final db = tree(
      limits: const Limits(parallel: 1, total: 2, tools: 2),
      now: () => time,
    );
    final a = begin(db);
    db.toolStep(a, 'tool1', 'read');
    expect(() => db.toolStep(a, 'tool2', 'search'), denied('toolLimit'));
    expect(() => db.accept('parent', 'b', spec), denied('parallelLimit'));
    db.cancel('parent', 'cancel', a);
    final b = begin(db, 'b');
    db.toolStep('parent', 'finish', 'selection');
    expect(() => db.accept('parent', 'c', spec), denied('delegationLimit'));
    time = 10000;
    expect(() => db.reserve(b, 'r', ['b'], 2), denied('deadline'));
    final blocked = tree(limits: const Limits(depth: 0));
    expect(() => blocked.accept('parent', 'd', spec), denied('depth'));
  });
  test('独立记录拒绝路径逃逸、软链接和硬链接', () {
    expect(() => RunFile.fromTicket('["../works","0"]'), throwsFormatException);
    final file = RunFile.create();
    RunLedger.create(scope: scope, now: () => 1, file: file).close();
    final path = '.local/${file.token}/events.sqlite';
    expect(Process.runSync('/bin/ln', [path, '$path.alias']).exitCode, 0);
    expect(() => RunLedger.reopen(file, () => 1), throwsFormatException);
    final other = RunFile.create();
    final source = File('.local/${other.token}/events.sqlite');
    source.renameSync('${source.path}.source');
    Link(source.path).createSync('events.sqlite.source');
    expect(() => RunLedger.reopen(other, () => 1), throwsFormatException);
  });
}
