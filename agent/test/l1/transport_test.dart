import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:novel_agent/src/harness/ledger.dart' show Denied;
import 'package:novel_agent/src/harness/protocol.dart' show digest;
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import '../../tool/openai_l1.dart' as l1;

const marker = 'SENSITIVE_FIXTURE_DETAIL';
const oldPath = 'docs/research/runs/2026-12-30-cache-fixed-03/fixed.json';

void main() {
  late Directory dir;
  setUp(
    () => dir = (Directory(
      '.local',
    )..createSync()).createTempSync('fixed04-fault-').absolute,
  );
  tearDown(() {
    for (final file in dir.listSync().whereType<File>()) {
      final text = file.readAsStringSync();
      expect(text.contains(marker), false);
      expect(text.contains('fixture-only-l1'), false);
      expect(text.contains('PRIVATE_REASONING_MARKER'), false);
    }
  });
  test('固定批和旧自主批派发退役，自主 02 无独立审批时在读取凭据前停止', () async {
    final config = (await Isolate.packageConfig)!.toFilePath();
    for (final command in [
      'cache-fixed-execute',
      'cache-fixed02-execute',
      'cache-fixed03-execute',
      'cache-fixed04-execute',
      'cache-free-execute',
      'cache-free02-execute',
    ]) {
      final worker = await Process.start(Platform.resolvedExecutable, [
        '--disable-dart-dev',
        '--packages=$config',
        'agent/tool/openai_l1.dart',
        command,
      ], includeParentEnvironment: false);
      worker.stdin.writeln('{}');
      await worker.stdin.close();
      expect(await worker.exitCode, 64);
      expect(await worker.stdout.transform(utf8.decoder).join(), isEmpty);
      final msg = await worker.stderr.transform(utf8.decoder).join();
      expect(
        msg,
        contains(command == 'cache-free02-execute' ? 'invalid' : 'retired'),
      );
    }
  });
  test('旧清单、旧授权和缓存分区均不复用，C 五份计数报文保持不变', () {
    final old = jsonDecode(File(oldPath).readAsStringSync()) as Json;
    final plan = l1.cachePlan('fixed');
    expect(plan['batch'], 'openai-cache-sol-fixed-04');
    expect(plan['previous'], old['batch']);
    expect(plan['trace'], old['trace']);
    expect(plan['order'], ['C']);
    expect(plan['tasks'].single['arm'], 'C');
    expect(plan['batchSeconds'], 330);
    expect(() => l1.cachePlan('abc'), throwsA(isA<Denied>()));
    for (final t in plan['tasks']) {
      final prior = (old['tasks'] as List).singleWhere(
        (p) => p['arm'] == t['arm'],
      );
      expect(t['partition'], isNot(prior['partition']));
      for (final (j, seal) in (t['frames'] as List).indexed) {
        expect(seal['countSha256'], prior['frames'][j]['countSha256']);
        expect(
          seal['generationSha256'],
          isNot(prior['frames'][j]['generationSha256']),
        );
      }
    }
    final now = DateTime.utc(2026, 12, 30, 14);
    final oldGrant = jsonEncode({
      'approve': l1.approvalId(old),
      'track': 'fixed',
      'counts': 15,
      'generations': 15,
      'ratesAndBalanceVerified': true,
      'freeCountVerified': true,
      'maxMicroUsd': 460800,
      'checkedUtc': now.toIso8601String(),
    });
    for (final p in [old, plan]) {
      expect(
        () => l1.checkCacheApproval(p, oldGrant, now),
        throwsA(isA<Denied>()),
      );
    }
  });

  for (final (name, err) in <(String, Object)>[
    ('socket', const SocketException(marker, osError: OSError(marker, 99))),
    ('handshake', const HandshakeException(marker)),
    ('certificate', const CertificateException(marker)),
    ('tls', const TlsException(marker)),
    (
      'httpProtocol',
      HttpException(marker, uri: Uri.parse('https://example.invalid/$marker')),
    ),
    ('unexpected', Exception(marker)),
    ('rejected', const Denied(marker)),
    ('timeout', TimeoutException(marker)),
  ]) {
    test('脱敏分类 $name 不保存异常内容', () async {
      final r = await l1.rehearseCache(
        dir,
        'fixed',
        reply: (count, b, n) async {
          if (!count) throw err;
          return l1.simulateCache(count, b, n);
        },
      );
      expect(r['stopped'], name);
      final t = r['attempts'].last['transport'];
      expect(t['phase'], 'fixture');
      expect(t['fault'], name);
      expect(r['heldMicroUsd'], 30720);
      expect(jsonEncode(r).contains(marker), false);
    });
  }
  test('建立连接失败时零生成、零预留', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final port = server.port;
    await server.close(force: true);
    final r = await l1.rehearseCache(dir, 'fixed', port: port);
    final t = r['attempts'].single['transport'];
    expect(t['phase'], 'opening');
    expect(t['fault'], 'socket');
    expect(r['generations'], 0);
    expect(r['heldMicroUsd'], 0);
  });

  for (final (fault, phase) in [
    ('dropFourth', 'awaitingHeaders'),
    ('hangHeaders', 'awaitingHeaders'),
    ('hangBody', 'readingBody'),
    ('cutBody', 'readingBody'),
    ('http', 'readingBody'),
    ('oversize', 'readingBody'),
    ('utf8', 'decodingUtf8'),
    ('json', 'decodingJson'),
    ('envelope', 'validatingEnvelope'),
    ('identity', 'validatingIdentity'),
    ('usage', 'metering'),
    ('cacheMode', 'validatingCache'),
    ('decision', 'parsingDecision'),
  ]) {
    test('回环 $fault 阶段和费用正确，仅停批一次', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final calls = <String>[];
      final hang = fault.startsWith('hang');
      server.listen((req) async {
        final count = req.uri.path.endsWith('/input_tokens');
        calls.add(req.uri.path);
        final body = jsonDecode(await utf8.decoder.bind(req).join()) as Json;
        final raw = await l1.simulateCache(count, body, calls.length);
        final res = req.response;
        res.headers.add('x-private', marker);
        if (!count) {
          switch (fault) {
            case 'dropFourth':
              if (calls.length == 8) {
                (await res.detachSocket(writeHeaders: false)).destroy();
                return;
              }
            case 'hangHeaders':
              return;
            case 'cutBody':
              final socket = await res.detachSocket(writeHeaders: false);
              socket.write(
                'HTTP/1.1 200 OK\r\nContent-Length: 999\r\nConnection: close\r\n\r\n$marker',
              );
              await socket.flush();
              await socket.close();
              socket.destroy();
              return;
            case 'hangBody':
              res.bufferOutput = false;
              res.contentLength = marker.length + 100;
              res.add(utf8.encode(marker));
              await res.flush();
              return;
            case 'http':
              res.statusCode = 503;
              res.write(marker);
            case 'oversize':
              res.write('x' * 1048577);
            case 'utf8':
              res.add([255]);
            case 'json':
              res.write('{"$marker":');
            case 'envelope':
              res.write('["$marker"]');
            case 'identity':
              raw['model'] = marker;
            case 'usage':
              raw['usage']['input_tokens'] = 999;
            case 'cacheMode':
              raw['prompt_cache_options']['mode'] = marker;
            case 'decision':
              raw['output'].last['content'].first['text'] = marker;
          }
        }
        if (count ||
            !['http', 'oversize', 'utf8', 'json', 'envelope'].contains(fault)) {
          res.write(jsonEncode(raw));
        }
        await res.close();
      });
      try {
        final r = await l1.rehearseCache(
          dir,
          'fixed',
          port: server.port,
          timeoutMs: hang ? 900 : 5000,
        );
        final last = r['attempts'].last, t = last['transport'];
        expect(t['phase'], phase, reason: "$fault ${r['stopped']} $t");
        expect(t['fault'], isNotNull);
        expect(t['atMs']['awaitingHeaders'], isA<int>());
        expect(
          t['http'],
          phase == 'awaitingHeaders'
              ? null
              : fault == 'http'
              ? 503
              : 200,
        );
        if (hang) expect(t['fault'], 'timeout');
        if (fault == 'cutBody') {
          expect(t['fault'], anyOf('httpProtocol', 'socket'));
          expect(t['receivedBytes'], marker.length);
        }
        if (fault == 'hangBody') expect(t['receivedBytes'], marker.length);
        if (fault == 'dropFourth') {
          expect(t['fault'], anyOf('socket', 'httpProtocol'));
          expect(r['knownMicroUsd'], 6600);
          expect(r['counts'], 4);
          expect(r['outcomes'], isEmpty);
          expect(r['attempts'].every((a) => a['arm'] == 'C'), true);
        }
        expect(calls, [
          for (var n = 0; n < (fault == 'dropFourth' ? 4 : 1); n++) ...[
            '/v1/responses/input_tokens',
            '/v1/responses',
          ],
        ]);
        final metered = fault == 'cacheMode' || fault == 'decision';
        expect(r['heldMicroUsd'], metered ? 0 : 30720);
        if (metered) expect(r['knownMicroUsd'], 2200);
        expect(r['complete'], false);
        expect(l1.inspectCacheMock(dir, 'fixed'), r);
        expect(jsonEncode(r).contains(marker), false);
      } finally {
        await server.close(force: true);
      }
    });
  }
  test('诊断额外字段或时间倒退，即使外层摘要更新也拒绝', () async {
    final r = await l1.rehearseCache(
      dir,
      'fixed',
      reply: (c, b, n) async => throw const SocketException('failed'),
    );
    final file = File("${dir.path}/${r['batch']}.json");
    final original = file.readAsStringSync();
    for (final edit in <void Function(Json)>[
      (t) => t['extra'] = 'notAllowed',
      (t) => t['fault'] = 'custom',
      (t) => t['atMs']['fixture'] = -1,
      (t) => t['phase'] = 'readingBody',
      (t) => t['http'] = 500,
    ]) {
      final d = jsonDecode(original)['data'];
      edit(d['attempts'].first['transport']);
      file.writeAsStringSync(jsonEncode({'data': d, 'hash': digest(d)}));
      expect(() => l1.inspectCacheMock(dir, 'fixed'), throwsA(anything));
    }
  });
}
