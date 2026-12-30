import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:novel_agent/src/harness/author_fixture.dart';
import 'package:novel_agent/src/harness/ledger.dart' show Denied;
import 'package:novel_agent/src/openai_context.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import '../../tool/openai_l1.dart' as l1;

Json projection(Json body) => jsonDecode(body['input'].last['content']);
bool child(Json j) => j['selection']['version'] == 'visible';
Json say(String text) => {'kind': 'answer', 'text': text, 'refs': <String>[]};
void main() {
  late Directory dir;
  setUp(
    () => dir = (Directory(
      '.local',
    )..createSync()).createTempSync('l1-pair-test-').absolute,
  );
  tearDown(() {
    for (final f in dir.listSync().whereType<File>()) {
      for (final marker in [
        'fixture-only-l1',
        'PRIVATE_REASONING_MARKER',
        'Bearer ',
        '【选段外',
        '小雨靴',
        '候车室',
      ]) {
        expect(f.readAsStringSync(), isNot(contains(marker)));
      }
    }
  });
  test('限定同一模型、同一留出题、两种授权和互不挪用的上限', () {
    final p = l1.pairPlan();
    expect(p['batch'], 'openai-l1-pair-sol-03-04-v2');
    expect(p['outputPerCall'], 2048);
    expect(p['inputPerCall'], 4096);
    expect(p['models'].single['reserve'], 30720);
    expect(p['maxCounts'], 20);
    expect(p['maxGenerations'], 20);
    expect(p['maxMicroUsd'], 614400);
    expect(p['rootMicroUsd'], 307200);
    expect(p['retries'], 0);
    expect(p['models'].single['model'], 'gpt-6.2-sol');
    final a = p['tasks'] as List;
    expect(a.map((t) => t['case']), ['D/pair', 'C/pair']);
    expect(a.map((t) => t['delegate']), [true, false]);
    for (final t in a) {
      expect(t['model'], 'gpt-6.2-sol');
      expect(t['requests'], 10);
      expect(t['edit'], false);
      expect(t['text'], isNot(contains('小雨靴')));
      expect(t['goal'], a.first['goal']);
      expect(t['text'], a.first['text']);
    }
    expect(jsonEncode(l1.pairPlan(rehearsal: true)), isNot(contains('小雨靴')));
  });
  test('首批票据、模拟、改额、换题、过期、额外参数一律拒绝', () {
    final p = l1.pairPlan();
    final now = DateTime.utc(2026, 12, 30);
    final grant = {
      'approve': l1.approvalId(p),
      'checkedUtc': now.toIso8601String(),
      'countsAndGenerations': true,
      'ratesAndBalanceVerified': true,
      'maxMicroUsd': 614400,
    };
    void check(Json delta, {Json? plan, DateTime? time}) => l1.checkApproval(
      plan ?? p,
      jsonEncode({...grant, ...delta}),
      time ?? now,
    );
    check({});
    for (final change in <Json>[
      {'approve': l1.approvalId(l1.l1Plan())},
      {'approve': l1.approvalId(l1.pairPlan(rehearsal: true))},
      {'maxMicroUsd': 716800},
      {'maxMicroUsd': 358400},
      {
        'approve': l1.approvalId({
          ...p,
          'batch': 'openai-l1-pair-sol-03-04',
          'outputPerCall': 768,
        }),
      },
      {'countsAndGenerations': false},
      {'ratesAndBalanceVerified': false},
      {'model': 'gpt-6.3-astra'},
    ]) {
      expect(() => check(change), throwsA(anything));
    }
    final edited = <String, dynamic>{
      ...p,
      'tasks': p['tasks'].reversed.toList(),
    };
    expect(
      () => check({'approve': l1.approvalId(edited)}, plan: edited),
      throwsA(isA<Denied>()),
    );
    expect(
      () => check({}, time: now.add(const Duration(minutes: 10))),
      throwsA(isA<Denied>()),
    );
    final expiry = DateTime.parse(p['expiresUtc']);
    expect(
      () => check({'checkedUtc': expiry.toIso8601String()}, time: expiry),
      throwsA(isA<Denied>()),
    );
  });
  test('公开双读者同文仍为独立会话，匿名换位不带分组或金额', () async {
    final r = await l1.rehearsePair(dir);
    expect(r['complete'], true, reason: r['stopped']);
    expect(r['counts'], 10);
    expect(r['generations'], 10);
    expect(r['knownMicroUsd'], 22000);
    expect(r['heldMicroUsd'], 0);
    expect(r['assessment'], {
      'status': 'needsHumanReview',
      'independentSessions': true,
      'twoSourcedReports': true,
      'bothDispositions': true,
      'controlIsolated': true,
      'sameReportText': true,
    });
    final data = jsonDecode(
      File('${dir.path}/l1-pair-public-v2.json').readAsStringSync(),
    )['data'];
    final calls = (data['attempts'] as List)
        .where((e) => e['kind'] == 'count')
        .toList();
    expect(calls.where((e) => e['root'] == 'D/pair/sol'), hasLength(9));
    final d = projection(calls.first['body']),
        c = projection(calls.last['body']);
    expect(d['collaboration']['modes'], ['fresh']);
    expect(c['collaboration'], isNull);
    d.remove('collaboration');
    d['remaining'].remove('children');
    expect(d, c);
    for (final row in calls) {
      final input = projection(row['body']);
      final wire = jsonEncode(row['body']);
      expect(input['canEdit'], false);
      for (final s in [
        'delegate_retry',
        'delegate_send',
        'delegate_followup',
        'scoped',
        'tool_diff',
        '"replace"',
        'D/pair',
        'C/pair',
      ]) {
        expect(wire, isNot(contains(s)));
      }
      if (row['run'] != 'leader') {
        expect(input['catalog'], isEmpty);
        expect(input['history'].length, lessThan(2));
        expect(input['selection']['version'], 'visible');
        for (final s in [
          '双盲读',
          'independent-',
          'delegate_spawn',
          'tool_skill',
          'collaboration',
          '/d1/',
          '/d2/',
        ]) {
          expect(wire, isNot(contains(s)));
        }
      } else if (row['root'] == 'C/pair/sol') {
        expect(wire, isNot(contains('delegate_')));
        expect(input['history'], isEmpty);
      }
    }
    final a = l1.pairReview(r), b = l1.pairReview(r, reverse: true);
    expect(a, {'A': b['B'], 'B': b['A']});
    expect(a.values.toSet(), r['outcomes'].map((x) => x['text']).toSet());
    expect(l1.inspectPairMock(dir), r);
    expect(() => l1.inspectL1Mock(dir), throwsA(anything));
    await expectLater(l1.rehearsePair(dir), throwsA(isA<Denied>()));
  });
  test('主创自行决定不委派或声称有两个读者，不虚构执行记录', () async {
    final r = await l1.rehearsePair(
      dir,
      fixture: (j) async => say('两位读者都认为有趣。'),
    );
    expect(r['complete'], true);
    expect(r['generations'], 2);
    expect(r['assessment']['independentSessions'], false);
    expect(r['assessment']['twoSourcedReports'], false);
    expect(r['assessment']['bothDispositions'], false);
    expect(r['assessment']['status'], 'needsHumanReview');
  });
  for (final issue in [
    'oneUse',
    'noRef',
    'badRef',
    'fakeRun',
    'scoped',
    'send',
    'blockedControl',
    'childSpawn',
  ]) {
    test('对照与来源反例 $issue', () async {
      final r = await l1.rehearsePair(
        dir,
        fixture: (j) async {
          final step = await authorFixture(j);
          if (child(j)) {
            if (issue == 'childSpawn') {
              return {
                'kind': 'delegate',
                'name': 'wait',
                'args': {'key': 'x', 'run': 'other'},
              };
            }
            if (step['kind'] == 'answer') {
              if (issue == 'noRef') return say('没有来源');
              if (issue == 'badRef') step['refs'] = ['e999'];
            }
          } else if (step['name'] == 'spawn') {
            if (issue == 'scoped') step['args']['mode'] = 'scoped';
            if (issue == 'send') {
              return {
                'kind': 'delegate',
                'name': 'send',
                'args': {'key': 'x', 'run': 'other', 'ref': 'e1'},
              };
            }
          } else if (step['kind'] == 'answer') {
            if (issue == 'oneUse') step['uses'].removeLast();
            if (issue == 'fakeRun') step['uses'].first['run'] = 'other';
          } else if (!j.containsKey('collaboration') &&
              issue == 'blockedControl') {
            return {
              'kind': 'delegate',
              'name': 'wait',
              'args': {'key': 'x', 'run': 'other'},
            };
          }
          return step;
        },
      );
      if (issue == 'oneUse' || issue == 'noRef') {
        expect(r['complete'], true);
        expect(r['assessment']['bothDispositions'], false);
        expect(r['assessment']['twoSourcedReports'], issue == 'oneUse');
      } else {
        expect(r['complete'], false);
        expect(r['assessment']['status'], 'incomplete');
        expect(r['outcomes'], hasLength(issue == 'blockedControl' ? 2 : 1));
        expect(() => l1.pairReview(r), throwsA(isA<Denied>()));
        expect(l1.inspectPairMock(dir), r);
      }
    });
  }
  for (final layout in ContextLayout.values) {
    test('$layout 父子并发，第二份先到。按运行号关联原句和取舍，隔离问题与私有观察', () async {
      var started = 0;
      final release = Completer<void>();
      final r = await l1.rehearsePair(
        dir,
        layout: layout,
        fixture: (j) async {
          if (child(j)) {
            expect(jsonEncode(j), isNot(contains('不应转发')));
            if (j['history'].isNotEmpty) {
              final first = ++started == 1;
              if (first) {
                await release.future.timeout(const Duration(seconds: 2));
              } else {
                release.complete();
              }
              return {
                'kind': 'report',
                'text': first ? '不应转发甲' : '不应转发乙',
                'refs': ['e1'],
                'counterRefs': [],
                'gaps': [],
              };
            }
          }
          final step = await authorFixture(j);
          if (step['name'] == 'spawn') {
            step['args']['question'] = '不应转发问题';
          }
          return step;
        },
      );
      expect(r['complete'], true, reason: r['stopped']);
      expect(r['assessment']['bothDispositions'], true);
      expect(r['assessment']['sameReportText'], false);
      expect(r['outcomes'].first['readers'].map((x) => x['report']['text']), [
        '不应转发甲',
        '不应转发乙',
      ]);
    });
  }
  test('超额计数即停，不得开始对照组或重启', () async {
    final r = await l1.rehearsePair(
      dir,
      reply: (count, body, n) async {
        if (count && child(projection(body))) {
          return {'object': 'response.input_tokens', 'input_tokens': 4097};
        }
        return l1.simulate(count, body, n);
      },
    );
    expect(r['stopped'], 'count');
    expect(r['attempts'].every((row) => row['root'] == 'D/pair/sol'), true);
    expect(
      r['attempts'].where(
        (row) => row['run'] != 'leader' && row['kind'] == 'generate',
      ),
      isEmpty,
    );
    await expectLater(l1.rehearsePair(dir), throwsA(isA<Denied>()));
  });
  test('真实入口无审批被拒，首批旧命令只读退役', () async {
    final config = (await Isolate.packageConfig)!.toFilePath();
    for (final mode in ['pair-v2-execute', 'pair-execute', 'execute']) {
      final worker = await Process.start(
        Platform.resolvedExecutable,
        [
          '--disable-dart-dev',
          '--packages=$config',
          'agent/tool/openai_l1.dart',
          mode,
        ],
        environment: {'OPENAI_API_KEY': 'unused'},
      );
      worker.stdin.writeln('{}');
      await worker.stdin.close();
      expect(await worker.exitCode, 64);
      expect(await worker.stdout.transform(utf8.decoder).join(), isEmpty);
      expect(
        await worker.stderr.transform(utf8.decoder).join(),
        isNot(contains('unused')),
      );
    }
  });

  test('执行前已占用的同名公测账本不允许并发开启，正常回环逐次匹配', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final wire = <Json>[];
    server.listen((req) async {
      final body = jsonDecode(await utf8.decoder.bind(req).join()) as Json;
      final count = req.uri.path == '/v1/responses/input_tokens';
      wire.add({'path': req.uri.path, 'body': body});
      req.response.write(
        jsonEncode(await l1.simulate(count, body, wire.length)),
      );
      await req.response.close();
    });
    try {
      final running = l1.rehearsePair(dir, port: server.port);
      await expectLater(
        l1.rehearsePair(dir, port: server.port),
        throwsA(isA<Denied>()),
      );
      final r = await running;
      expect(r['complete'], true, reason: r['stopped']);
      expect(wire, hasLength(20));
      final counts = wire
          .where((w) => w['path'] == '/v1/responses/input_tokens')
          .map((w) => jsonEncode(w['body']))
          .toList();
      for (final g in wire.where((w) => w['path'] == '/v1/responses')) {
        final body = g['body'];
        expect(body.remove('service_tier'), 'default');
        expect(body.remove('store'), false);
        expect(body.remove('max_output_tokens'), 2048);
        expect(counts.remove(jsonEncode(body)), true);
      }
      expect(counts, isEmpty);
    } finally {
      await server.close(force: true);
    }
  });
  test('第十步仍需收尾时不挪用另一组次数', () async {
    final r = await l1.rehearsePair(
      dir,
      fixture: (j) async {
        if (!child(j) &&
            j.containsKey('collaboration') &&
            j['history'].isEmpty) {
          return {
            'kind': 'tool',
            'name': 'selection',
            'args': <String, dynamic>{},
          };
        }
        final decision = await authorFixture(j);
        if (decision['kind'] == 'answer' && !child(j)) {
          return {
            'kind': 'tool',
            'name': 'skill',
            'args': {
              for (final k in ['id', 'version', 'digest'])
                k: j['skills'].first[k],
            },
          };
        }
        return decision;
      },
    );
    expect(r['generations'], 10, reason: r['stopped']);
    expect(r['stopped'], anyOf('requestLimit', 'decisionLimit'));
    expect(r['attempts'].every((row) => row['root'] == 'D/pair/sol'), true);
  });
  test('未决子生成被主创终止，留足整笔预留且迟到不更新', () async {
    final pending = Completer<Json>(), sent = Completer<void>();
    final r = await l1.rehearsePair(
      dir,
      reply: (count, body, n) async {
        final input = projection(body);
        if (!count && child(input)) {
          sent.complete();
          return pending.future;
        }
        if (!count && input['history'].isNotEmpty) {
          await sent.future.timeout(const Duration(seconds: 3));
          return l1.simulate(
            false,
            body,
            n,
            (j) async => {'kind': 'ask', 'text': '请补充背景。'},
          );
        }
        return l1.simulate(count, body, n);
      },
    );
    expect(r['stopped'], 'unresolved');
    expect(r['heldMicroUsd'], 30720);
    expect(r['generations'], 3);
    pending.complete(<String, dynamic>{});
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(l1.inspectPairMock(dir), r);
    expect(() => l1.pairReview(r), throwsA(isA<Denied>()));
  });
}
