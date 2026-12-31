import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:novel_agent/src/harness/ledger.dart' show Denied;
import 'package:novel_agent/src/harness/protocol.dart' show digest;
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';
import '../../tool/openai_l1.dart' as l1;

String hash(Json j) => sha256.convert(utf8.encode(jsonEncode(j))).toString();
Json read(File f) => jsonDecode(f.readAsStringSync());
void main() {
  late Directory dir;
  setUp(
    () => dir = (Directory(
      '.local',
    )..createSync()).createTempSync('abc-wire-').absolute,
  );
  tearDown(() {
    for (final f in dir.listSync().whereType<File>()) {
      final content = f.readAsStringSync();
      for (final marker in [
        'fixture-only-l1',
        'PRIVATE_REASONING_MARKER',
        'Bearer ',
        '【选段外',
        'BAD_PROVIDER_BODY',
      ]) {
        expect(content.contains(marker), false, reason: marker);
      }
    }
  });
  for (final track in ['fixed', 'free']) {
    test('$track 独立授权绑定冻结清单、版本、时间、金额、次数和材料', () {
      final fixed = track == 'fixed', p = l1.cachePlan(track);
      final n = fixed ? 5 : 9;
      expect(p['maxMicroUsd'], n * 30720);
      expect(p['maxGenerations'], n);
      expect(p['maxCounts'], n);
      expect(p['retries'], 0);
      expect(p['models'].single['model'], 'gpt-6.2-sol');
      expect(p['tasks'].map((t) => t['partition']).toSet(), hasLength(1));
      expect(p['tasks'].map((t) => t['text']).toSet(), hasLength(1));
      final now = DateTime.utc(2026, 12, 30, 13);
      final grant = <String, dynamic>{
        'track': track,
        'approve': l1.approvalId(p),
        'counts': n,
        'generations': n,
        'maxMicroUsd': n * 30720,
        'checkedUtc': now.toIso8601String(),
        'freeCountVerified': true,
        'ratesAndBalanceVerified': true,
      };
      void check(Json change, {Json? override, DateTime? at}) =>
          l1.checkCacheApproval(
            override ?? p,
            jsonEncode({...grant, ...change}),
            at ?? now,
          );
      if (fixed) {
        expect(() => check({}), throwsA(isA<Denied>()));
        return;
      }
      check({});
      for (final delta in <Json>[
        {'approve': l1.approvalId(l1.cachePlan(fixed ? 'free' : 'fixed'))},
        {'approve': l1.approvalId(l1.pairPlan())},
        {'freeCountVerified': false},
        {'ratesAndBalanceVerified': false},
        {'counts': n + 1},
        {'generations': n + 1},
        {'maxMicroUsd': n * 30720 + 1},
        {'retry': true},
        {'track': fixed ? 'free' : 'fixed'},
      ]) {
        expect(() => check(delta), throwsA(anything));
      }
      for (final q in [
        l1.cachePlan(track, mock: true),
        {...p, 'retries': 1},
        {...p, 'endpoint': 'http://localhost'},
        {
          ...p,
          'order': ['B'],
        },
        {...p, 'connectionPolicy': null},
        {...p, 'leaderLimit': 6},
        {...p, 'childRequests': 3},
        {...p, 'maxChildren': 3},
        {...p, 'outputPerCall': 1},
      ]) {
        expect(
          () => check({'approve': l1.approvalId(q)}, override: q),
          throwsA(isA<Denied>()),
        );
      }
      expect(
        () => check({}, at: now.add(const Duration(minutes: 10))),
        throwsA(isA<Denied>()),
      );
      final end = DateTime.parse(p['expiresUtc']);
      expect(
        () => check({'checkedUtc': end.toIso8601String()}, at: end),
        throwsA(isA<Denied>()),
      );
    });
    test('$track 回环 HTTP 逐字节匹配计数与生成，实际传输前已有两份摘要和费用预留', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final captures = <String>[];
      final plan = l1.cachePlan(track, mock: true);
      final journal = File('${dir.path}/${plan['batch']}.json');
      server.listen((req) async {
        final text = await utf8.decoder.bind(req).join();
        final bytesHash = sha256.convert(utf8.encode(text)).toString();
        final what = req.uri.path == '/v1/responses/input_tokens'
            ? 'count'
            : 'generate';
        final snapshot = read(journal)['data'];
        final pending = (snapshot['attempts'] as List).where(
          (j) => j['wireSha256'] == bytesHash && j['state'] == 'unknown',
        );
        expect(pending, isNotEmpty);
        expect(
          pending
              .first['seal']['${what == "count" ? "count" : "generation"}Sha256'],
          bytesHash,
        );
        expect(pending.first['reserve'], what == 'count' ? 0 : 30720);
        captures.add(bytesHash);
        final raw = await l1.simulateCache(
          what == 'count',
          jsonDecode(text),
          captures.length,
        );
        req.response.write(jsonEncode(raw));
        await req.response.close();
      });
      try {
        final future = l1.rehearseCache(dir, track, port: server.port);
        await expectLater(
          () => l1.rehearseCache(dir, track),
          throwsA(isA<Denied>()),
        );
        final r = await future;
        expect(r['complete'], true, reason: r['stopped']);
        expect(r['counts'], plan['maxCounts']);
        expect(r['generations'], plan['maxGenerations']);
        expect(r['heldMicroUsd'], 0);
        expect(r['knownMicroUsd'], plan['maxGenerations'] * 2200);
        final rows = (read(journal)['data']['attempts'] as List).cast<Json>();
        expect(captures, unorderedEquals(rows.map((r) => r['wireSha256'])));
        for (final c in rows.where((r) => r['kind'] == 'count')) {
          final g = rows.singleWhere(
            (r) => r['key'] == c['key'] && r['kind'] == 'generate',
          );
          expect(g['seal'], c['seal']);
          final body = Map<String, dynamic>.of(g['body']);
          expect(
            body.remove('prompt_cache_key'),
            c['run'] == 'leader'
                ? plan['tasks'].single['partition']
                : 'novel-free02-C-sol-reader-${c['run'].split('/')[1].substring(1)}',
          );
          if (c['arm'] == 'C') {
            expect(body.remove('prompt_cache_options'), {'mode': 'explicit'});
          }
          expect(body.remove('store'), false);
          expect(body.remove('max_output_tokens'), 2048);
          expect(body.remove('service_tier'), 'default');
          expect(jsonEncode(body), jsonEncode(c['body']));
          expect(body.containsKey('prompt_cache_options'), false);
          expect(c['manifest'], digest(plan));
          expect(g['run'], c['run']);
        }
        for (final arm in plan['order']) {
          final group = r['cacheSummary'][arm];
          expect(group['sessions']['leader']['followups']['calls'], 4);
          expect(group['sessions'].length, track == 'fixed' ? 1 : 3);
        }
        expect(l1.inspectCacheMock(dir, track), r);
        if (track == 'fixed') {
          expect(() => l1.cacheReview(r), throwsA(isA<Denied>()));
          expect(rows.every((r) => r['run'] == 'leader'), true);
          final live = l1.cachePlan('fixed');
          // Replacing only the generation partition recovers each original
          // 03 C wire digest, including the exact explicit breakpoints.
          final old = jsonDecode(
            File(
              'docs/research/runs/2026-12-30-cache-fixed-03/fixed.json',
            ).readAsStringSync(),
          )['tasks'].last;
          for (final (i, g)
              in rows.where((r) => r['kind'] == 'generate').indexed) {
            final prior = Map<String, dynamic>.of(g['body'])
              ..['prompt_cache_key'] = old['partition'];
            expect(hash(prior), old['frames'][i]['generationSha256']);
          }
          for (final t in live['tasks']) {
            expect(
              rows
                  .where((r) => r['kind'] == 'count' && r['arm'] == t['arm'])
                  .map((r) => r['seal']),
              t['frames'],
            );
          }
        } else {
          expect(l1.cacheReview(r), {'text': r['outcomes'].single['text']});
          expect(r['assessment']['bothDispositions'], true);
          expect(r['assessment'].containsKey('controlIsolated'), false);
          expect(
            r['outcomes'].every(
              (o) => o['readers'].length == 2 && o['uses'].length == 2,
            ),
            true,
          );
        }
      } finally {
        await server.close(force: true);
      }
    });
  }
  test('回放生成的选择不能改变下一帧，首轮返回结束也不会实际执行', () async {
    final report = await l1.rehearseCache(
      dir,
      'fixed',
      reply: (count, body, n) async {
        final raw = await l1.simulateCache(count, body, n);
        if (!count) {
          raw['output'].last['content'].first['text'] = jsonEncode({
            'decision': {
              'stop': {'text': '只记录，不执行'},
            },
          });
        }
        return raw;
      },
    );
    expect(report['complete'], true, reason: report['stopped']);
    expect(report['outcomes'].first['actions'], List.filled(5, 'stop'));
    expect(report['generations'], 5);
  });
  for (final error in [
    'oversize',
    'noUsage',
    'mismatch',
    'implicit',
    'ttl',
    'partial',
    'noWrites',
    'incomplete',
    'repeatId',
  ]) {
    test('$error 异常停批且不重试，已知费用与未知预留分列', () async {
      final r = await l1.rehearseCache(
        dir,
        'fixed',
        reply: (count, b, n) async {
          final j = await l1.simulateCache(count, b, n);
          if (count) {
            if (error == 'oversize') j['input_tokens'] = 4097;
            return j;
          }
          switch (error) {
            case 'noUsage':
              j.remove('usage');
            case 'mismatch':
              j['usage']['input_tokens'] = 601;
            case 'implicit':
              j['prompt_cache_options']['mode'] = 'implicit';
            case 'ttl':
              j['prompt_cache_options']['ttl'] = '12h';
            case 'partial':
              j['prompt_cache_options'].remove('mode');
            case 'noWrites':
              j['usage']['input_tokens_details'].remove('cache_write_tokens');
            case 'incomplete':
              j['status'] = 'incomplete';
            case 'repeatId':
              j['id'] = 'resp_same';
          }
          return j;
        },
      );
      expect(r['complete'], false);
      expect(r['counts'], error == 'repeatId' ? 2 : 1);
      expect(
        r['generations'],
        error == 'oversize'
            ? 0
            : error == 'repeatId'
            ? 2
            : 1,
      );
      expect(
        r['heldMicroUsd'],
        ['mismatch', 'noUsage', 'repeatId'].contains(error) ? 30720 : 0,
      );
      expect(
        r['knownMicroUsd'],
        ['oversize', 'mismatch', 'noUsage'].contains(error)
            ? 0
            : error == 'noWrites'
            ? 2500
            : 2200,
      );
      expect(l1.inspectCacheMock(dir, 'fixed'), r);
    });
  }
  test('改写断点、预留、会话或次序后即使重算外层摘要也不能复读通过', () async {
    final r = await l1.rehearseCache(dir, 'fixed');
    final f = File('${dir.path}/${r['batch']}.json');
    final saved = f.readAsStringSync();
    for (final edit in <void Function(List)>[
      (a) => a[1]['body']['prompt_cache_options'] = {'mode': 'implicit'},
      (a) => a[1]['body']['prompt_cache_key'] = 'wrong',
      (a) => a[1]['reserve'] = 0,
      (a) => a[1]['run'] = 'peer',
      (a) => a[1]['arm'] = 'B',
      (a) => a[1]['seal']['generationSha256'] = 'wrong',
      (a) => a.removeAt(1),
    ]) {
      final data = jsonDecode(saved)['data'];
      final rows = data['attempts'] as List;
      edit(rows);
      for (final row in rows) {
        row['hash'] = digest(row['body']);
        row['wireSha256'] = hash(row['body']);
      }
      f.writeAsStringSync(jsonEncode({'data': data, 'hash': digest(data)}));
      expect(() => l1.inspectCacheMock(dir, 'fixed'), throwsA(anything));
    }
  });
  test('回环计数返回重定向时立即停止，不转发凭证或发起生成', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var calls = 0;
    server.listen((req) async {
      calls++;
      await req.drain<void>();
      req.response.statusCode = 307;
      req.response.headers.set(
        'location',
        'http://127.0.0.1:${server.port}/redirect',
      );
      req.response.write('BAD_PROVIDER_BODY');
      await req.response.close();
    });
    try {
      final r = await l1.rehearseCache(dir, 'fixed', port: server.port);
      expect(r['stopped'], 'http');
      expect(calls, 1);
      expect(r['generations'], 0);
      expect(r['heldMicroUsd'], 0);
    } finally {
      await server.close(force: true);
    }
  });
  test('轨迹目录不能通过符号链接指向其他位置', () async {
    final nested = dir.createTempSync('real-');
    final alias = Link('${dir.path}/alias')..createSync(nested.path);
    await expectLater(
      () => l1.rehearseCache(Directory(alias.path), 'fixed'),
      throwsA(isA<Denied>()),
    );
    expect(nested.listSync(), isEmpty);
  });
  test('强杀后整笔保留，同批不能重新认领', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final ready = Completer<void>();
    server.listen((req) async {
      await req.drain<void>();
      if (req.uri.path.endsWith('input_tokens')) {
        req.response.write(
          '{"object":"response.input_tokens","input_tokens":600}',
        );
        await req.response.close();
      } else {
        ready.complete();
      }
    });
    final worker = await Process.start(Platform.resolvedExecutable, [
      '--disable-dart-dev',
      '--packages=${(await Isolate.packageConfig)!.toFilePath()}',
      'agent/test/l1/cache_worker.dart',
      dir.path,
      '${server.port}',
    ], includeParentEnvironment: false);
    try {
      await ready.future.timeout(const Duration(seconds: 15));
      worker.kill(ProcessSignal.sigkill);
      await worker.exitCode;
      final r = l1.inspectCacheMock(dir, 'fixed');
      expect(r['complete'], false);
      expect(r['heldMicroUsd'], 30720);
      expect(r['attempts'].last['state'], 'unknown');
      expect(r['attempts'].last['transport']['phase'], 'awaitingHeaders');
      expect(r['attempts'].last['transport']['fault'], isNull);
      await expectLater(
        () => l1.rehearseCache(dir, 'fixed'),
        throwsA(isA<Denied>()),
      );
    } finally {
      worker.kill();
      await server.close(force: true);
    }
  });
}
