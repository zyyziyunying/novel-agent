import 'dart:io';

import '../../tool/openai_l1.dart';

Future<void> main(List<String> args) async {
  final tls = args.length == 3;
  final report = await rehearseCache(
    Directory(args.first),
    'fixed',
    port: int.parse(args[1]),
    timeoutMs: tls ? 1500 : null,
    loopbackTls: tls
        ? (SecurityContext()..setTrustedCertificates(args[2]))
        : null,
  );
  await finishCacheCommand(report);
}
