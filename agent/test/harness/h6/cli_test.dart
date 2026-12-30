import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:test/test.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_contracts/novel_contracts.dart';

void main() {
  test('默认只列计划，未知入口和外部路径一律拒绝，不读取或回显环境数据', () async {
    final config = (await Isolate.packageConfig)!.toFilePath();
    const marker = 'H6_ENVIRONMENT_CANARY';
    final root = Directory('.local').createTempSync('h6-guard-');
    final probe = File('${root.path}/$marker');
    probe.writeAsStringSync('unchanged');
    Future<ProcessResult> run(List<String> args) => Process.run(
      Platform.resolvedExecutable,
      [
        '--disable-dart-dev',
        '--packages=$config',
        'agent/tool/h6_trial.dart',
        ...args,
      ],
      environment: {
        'DEEPSEEK_API_KEY': marker,
        'DEEPSEEK_MODEL': marker,
        'NOVEL_DATA_DIR': root.path,
        'NOVEL_SESSION_TOKEN': marker,
      },
    );
    final result = await run([]);
    expect(result.exitCode, 0);
    expect(result.stderr, isEmpty);
    expect(result.stdout, isNot(contains(marker)));
    final plans = (result.stdout as String)
        .trim()
        .split('\n')
        .map((s) => jsonDecode(s) as Json)
        .toList();
    expect(plans.map((p) => p['batch']), ['l0', 'l1']);
    for (final plan in plans) {
      final hash = plan.remove('digest');
      expect(hash, digest(plan));
      expect(plan['live'], false);
      expect(plan['liveInputVerified'], false);
      expect(plan['retries'], 0);
    }
    for (final args in [
      ['live', 'l0'],
      ['mock', 'l1', probe.path],
    ]) {
      final blocked = await run(args);
      expect(blocked.exitCode, 64);
      expect(blocked.stdout, isEmpty);
      expect(blocked.stderr, isNot(contains(marker)));
    }
    expect(root.listSync(), hasLength(1));
    expect(probe.readAsStringSync(), 'unchanged');
  }, timeout: const Timeout(Duration(minutes: 1)));
}
