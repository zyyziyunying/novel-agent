import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:novel_agent/src/harness/protocol.dart' show digest;
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import '../../tool/openai_l1.dart' as l1;

void main() {
  final host = InternetAddress.loopbackIPv4;
  late SecurityContext serverTls, trusted;
  late List<int> certificate;
  late Directory dir;
  late HttpServer server;
  final ports = <int>[];
  final paths = <String>[];

  setUpAll(() async {
    // Ephemeral loopback identity. No changes to system roots or SDK defaults.
    final temp = (Directory('.local')..createSync()).createTempSync('tls-');
    try {
      final cert = '${temp.path}/loopback.pem', key = '${temp.path}/key.pem';
      final p = await Process.run('openssl', [
        'req',
        '-x509',
        '-newkey',
        'rsa:2048',
        '-nodes',
        '-days',
        '1',
        '-subj',
        '/CN=127.0.0.1',
        '-addext',
        'subjectAltName=IP:127.0.0.1',
        '-addext',
        'extendedKeyUsage=serverAuth',
        '-addext',
        'basicConstraints=critical,CA:FALSE',
        '-out',
        cert,
        '-keyout',
        key,
      ]);
      expect(p.exitCode, 0, reason: '需要支持 req -addext 的 OpenSSL');
      serverTls = SecurityContext()
        ..useCertificateChain(cert)
        ..usePrivateKey(key);
      certificate = File(cert).readAsBytesSync();
      trusted = SecurityContext()..setTrustedCertificates(cert);
    } finally {
      temp.deleteSync(recursive: true);
    }
  });

  setUp(() async {
    dir = Directory('.local').createTempSync('fixed04-tls-').absolute;
    server = await HttpServer.bindSecure(host, 0, serverTls);
    ports.clear();
    paths.clear();
  });

  tearDown(() async {
    await server.close(force: true);
    dir.deleteSync(recursive: true);
  });

  void listen({
    int? closeAfter,
    bool closeAll = false,
    int? reject,
    bool overlap = false,
  }) {
    final concurrent = Completer<void>();
    var waiting = 0;
    server.listen((req) async {
      expect(req.persistentConnection, true);
      ports.add(req.connectionInfo!.remotePort);
      paths.add(req.uri.path);
      // Reserve the response ID before reading bytes on concurrent sockets.
      final ordinal = paths.length;
      final count = req.uri.path.endsWith('input_tokens');
      if (overlap && !count && ordinal > 2 && !concurrent.isCompleted) {
        if (++waiting == 2) concurrent.complete();
        await concurrent.future.timeout(const Duration(seconds: 5));
      }
      final data = jsonDecode(await utf8.decoder.bind(req).join()) as Json;
      final raw = await l1.simulateCache(count, data, ordinal);
      if (reject == ordinal) raw.remove('prompt_cache_options');
      if (closeAll || ordinal == closeAfter) {
        req.response.persistentConnection = false;
      }
      req.response.write(jsonEncode(raw));
      await req.response.close();
    });
  }

  Future<Json> run({int? port, SecurityContext? context, int? timeout}) =>
      l1.rehearseCache(
        dir,
        'fixed',
        port: port ?? server.port,
        loopbackTls: context ?? trusted,
        timeoutMs: timeout,
      );

  Future<void> released() async {
    for (var i = 0; i < 100 && server.connectionsInfo().total > 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(server.connectionsInfo().total, 0);
  }

  for (final closeAll in [false, true]) {
    test('TLS 回环五帧同源串行，服务端逐次关闭=$closeAll', () async {
      listen(closeAll: closeAll);
      final r = await run();
      expect(r['complete'], true, reason: r['stopped']);
      expect(paths, [
        for (var i = 0; i < 5; i++) ...[
          '/v1/responses/input_tokens',
          '/v1/responses',
        ],
      ]);
      expect(ports.toSet(), hasLength(closeAll ? 10 : 1));
      final rows = (r['attempts'] as List).cast<Json>();
      expect(rows.map((a) => a['transport']['link']), [
        'first',
        ...List.filled(9, closeAll ? 'changed' : 'same'),
      ]);
      expect(
        rows.every((a) => a['transport']['peerPersistent'] == !closeAll),
        true,
      );
      expect(r['knownMicroUsd'], 11000);
      expect(l1.inspectCacheMock(dir, 'fixed'), r);
      await released();

      final file = File('${dir.path}/${r['batch']}.json');
      final data = jsonDecode(file.readAsStringSync())['data'];
      data['attempts'][1]['transport']['link'] = closeAll ? 'same' : 'first';
      file.writeAsStringSync(jsonEncode({'data': data, 'hash': digest(data)}));
      expect(() => l1.inspectCacheMock(dir, 'fixed'), throwsA(anything));
    });
  }

  test('自主 C 主创与两个并发读者各自复用一条 TLS 连接', () async {
    listen(overlap: true);
    final r = await l1.rehearseCache(
      dir,
      'free',
      port: server.port,
      loopbackTls: trusted,
    );
    expect(r['complete'], true, reason: r['stopped']);
    final rows = (r['attempts'] as List).cast<Json>();
    expect(ports, hasLength(18));
    expect(
      ports.toSet().map((p) => ports.where((x) => x == p).length),
      unorderedEquals([10, 4, 4]),
    );
    final sessions = rows.map((a) => a['run']).toSet();
    expect(sessions, hasLength(3));
    final stats = r['cacheSummary']['C']['connectionsByRun'];
    expect(stats.keys.toSet(), sessions);
    for (final run in sessions) {
      expect(stats[run]['first'], 1);
      expect(stats[run]['same'], run == 'leader' ? 9 : 3);
      expect(stats[run]['peerClose'], 0);
      expect(stats[run]['openingMs'], greaterThanOrEqualTo(0));
    }
    for (final run in sessions) {
      final stream = rows.where((a) => a['run'] == run);
      expect(stream.map((a) => a['transport']['link']), [
        'first',
        ...List.filled(run == 'leader' ? 9 : 3, 'same'),
      ]);
    }
    expect(l1.inspectCacheMock(dir, 'free'), r);
    await released();
  });

  test('三模板模拟之间关闭连接，每组独立复用', () async {
    listen();
    final r = await l1.rehearseCache(
      dir,
      'abc',
      port: server.port,
      loopbackTls: trusted,
    );
    expect(r['complete'], true);
    expect(ports.toSet(), hasLength(3));
    expect(ports, hasLength(30));
    for (var offset = 0; offset < 30; offset += 10) {
      expect(ports.skip(offset).take(10).toSet(), hasLength(1));
    }
    await released();
  });

  test('TLS 缓存回执遭拒后释放空闲连接，不派发下一帧', () async {
    listen(reject: 2);
    final r = await run();
    expect(r['stopped'], 'cacheMode');
    expect(r['knownMicroUsd'], 2200);
    expect(ports, hasLength(2));
    expect(ports.first, ports.last);
    await released();
  });

  test('不信任临时证书时停在首次计数，绝不放宽校验', () async {
    listen();
    final r = await run(context: SecurityContext());
    expect(r['stopped'], anyOf('handshake', 'certificate'));
    expect(r['attempts'].single['transport']['phase'], 'opening');
    expect(r['generations'], 0);
    expect(paths, isEmpty);
  });

  Future<Json> runStalledWorker(int port) async {
    final cert = File('${dir.path}/loopback.pem')
      ..writeAsBytesSync(certificate);
    final process = await Process.start(Platform.resolvedExecutable, [
      '--disable-dart-dev',
      '--packages=${(await Isolate.packageConfig)!.toFilePath()}',
      'agent/test/l1/cache_worker.dart',
      dir.path,
      '$port',
      cert.path,
    ], includeParentEnvironment: false);
    try {
      expect(await process.exitCode.timeout(const Duration(seconds: 12)), 1);
      expect(jsonDecode(await process.stdout.transform(utf8.decoder).join()), {
        'complete': false,
        'stopped': 'timeout',
      });
      expect(await process.stderr.transform(utf8.decoder).join(), isEmpty);
      return l1.inspectCacheMock(dir, 'fixed');
    } finally {
      process.kill();
    }
  }

  for (final stall in [false, true]) {
    test('C2 计数后换连接，生成握手${stall ? '超时' : '失败'}即停，保留预留', () async {
      // Forward the first TLS connection to the fixture. After three
      // successful requests, the server closes it. The next handshake
      // either stalls or receives invalid TLS, before any HTTP bytes.
      listen(closeAfter: 3);
      final relay = await ServerSocket.bind(host, 0);
      final sockets = <Socket>[];
      var connections = 0;
      final disconnected = Completer<void>();
      relay.listen((socket) async {
        sockets.add(socket);
        if (++connections == 1) {
          final upstream = await Socket.connect(host, server.port);
          sockets.add(upstream);
          await Future.wait([
            socket.cast<List<int>>().pipe(upstream),
            upstream.cast<List<int>>().pipe(socket),
          ]);
        } else {
          socket.listen(
            (_) {
              if (!stall) socket.write('INVALID_TLS_FIXTURE');
            },
            onDone: () {
              if (!disconnected.isCompleted) disconnected.complete();
            },
          );
        }
      });
      try {
        final r = stall
            ? await runStalledWorker(relay.port)
            : await run(port: relay.port, timeout: 5000);
        expect(r['stopped'], stall ? 'timeout' : 'handshake');
        expect(r['counts'], 2);
        expect(r['generations'], 2);
        expect(r['knownMicroUsd'], 2200);
        expect(r['heldMicroUsd'], 30720);
        expect(paths, [
          '/v1/responses/input_tokens',
          '/v1/responses',
          '/v1/responses/input_tokens',
        ]);
        final t = r['attempts'].last['transport'];
        expect(t['atMs'].keys, ['reserved', 'opening']);
        expect(t['link'], isNull);
        expect(t['http'], isNull);
        expect(t['receivedBytes'], 0);
        expect(jsonEncode(r), isNot(contains('INVALID_TLS_FIXTURE')));
        await disconnected.future.timeout(const Duration(seconds: 3));
        expect(connections, 2);
        expect(l1.inspectCacheMock(dir, 'fixed'), r);
      } finally {
        await relay.close();
        for (final socket in sockets) {
          socket.destroy();
        }
      }
    });
  }
}
