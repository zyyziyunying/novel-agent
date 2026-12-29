// Rehearse an upgrade using only a fresh temporary fixture and pinned source.
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';

void check(bool ok, String message) {
  if (!ok) throw StateError(message);
}

Future<void> main() async {
  final parent = Directory('.local')..createSync(recursive: true);
  final stage = parent.createTempSync('s3-upgrade-').absolute;
  final root = Directory('${stage.path}/data');
  File('${stage.path}/synthetic-only').createSync();
  final config = File.fromUri((await Isolate.packageConfig)!);
  final packages = jsonDecode(config.readAsStringSync());
  final archive = '${stage.path}/old.tar';
  final source = Directory('${stage.path}/source')..createSync();
  final git = await Process.run('git', [
    'archive',
    '--output=$archive',
    '28dc9d5c616d0f5da5ba251055663e9653fb517a',
    'agent/lib',
    'packages/novel_contracts/lib',
  ]);
  check(git.exitCode == 0, '需要 v0.3.0 的本地提交');
  check(
    (await Process.run('tar', ['-xf', archive, '-C', source.path])).exitCode ==
        0,
    '无法展开旧代码',
  );
  for (final p in packages['packages']) {
    final uri = switch (p['name']) {
      'novel_agent' => source.uri.resolve('agent/'),
      'novel_contracts' => source.uri.resolve('packages/novel_contracts/'),
      _ => config.uri.resolve(p['rootUri']),
    };
    p['rootUri'] = uri.toString();
  }
  final mapped = File('${stage.path}/legacy.json')
    ..writeAsStringSync(jsonEncode(packages));
  Future<ProcessResult> legacy(String mode, [Directory? restored]) =>
      Process.run(
        Platform.resolvedExecutable,
        [
          '--packages=${mapped.path}',
          'agent/tool/s3_legacy_fixture.dart',
          (restored ?? root).path,
          mode,
        ],
        environment: {'PATH': Platform.environment['PATH']!},
        includeParentEnvironment: false,
      );
  final created = await legacy('create');
  check(
    created.exitCode == -ProcessSignal.sigkill.signalNumber,
    created.stderr,
  );
  final original = created.stdout.toString().trim();
  final file = '${root.path}/${SqliteLibrary.fileName}';
  check(File('$file-wal').lengthSync() > 0, '演练要求写入未合并的 WAL');
  final stages = <Directory>[];
  try {
    SqliteLibrary.open(
      root,
      beforeUpgradeCommit: (backup, db) {
        stages.add(backup);
        check(db.userVersion == 4, '未进入迁移事务');
        db.execute("UPDATE works SET title='必须回滚'");
        throw const FormatException('injected');
      },
    );
    throw StateError('未注入失败');
  } on FormatException catch (e) {
    check(e.message == 'injected', e.message);
  }
  final after = await legacy('read');
  check(
    after.exitCode == 0 && after.stdout.toString().trim() == original,
    '旧程序回读不一致',
  );
  final store = SqliteLibrary.open(
    root,
    beforeUpgradeCommit: (backup, _) => stages.add(backup),
  );
  check(jsonEncode((await store.load()).toJson()) == original, '迁移前后快照不一致');
  check(
    store.covered('legacy') == 1 && store.receipt('memory') != null,
    '记忆或回执丢失',
  );
  final run = store.workflows('legacy', task: 'draft')['runs'].single;
  check(run['binding'] == null && run['candidate'] != null, '旧任务被错误赋值');
  store.changeSettings(
    SettingsChange.fromJson({
      'action': 'setWork',
      'requestId': 'save-config',
      'expectedConfigRevision': 0,
      'work': 'legacy',
      'overrides': {
        'roles': {
          'plan': {'thinking': 'high'},
        },
      },
    }),
    null,
  );
  store.close();
  final old = await legacy('read');
  check(
    old.exitCode != 0 && old.stderr.toString().contains('存储格式不支持'),
    '旧程序未被拒绝',
  );
  final reopened = SqliteLibrary.open(
    root,
    beforeUpgradeCommit: (_, _) => throw StateError('重复迁移'),
  );
  check(
    reopened.modelSettings(null).revision == 1 &&
        jsonEncode((await reopened.load()).toJson()) == original,
    '重开数据不一致',
  );
  reopened.close();
  check(stages.length == 2, '应分别保存失败和成功尝试的备份');
  final migrated = sqlite3.open(file, mode: OpenMode.readOnly);
  var checkedTables = 0;
  for (final backup in stages) {
    final db = sqlite3.open(
      backup.uri.resolve('library.sqlite?immutable=1').toString(),
      uri: true,
      mode: OpenMode.readOnly,
    );
    check(
      db.userVersion == 3 &&
          db.select('PRAGMA integrity_check').single.values.first == 'ok',
      '备份不可读',
    );
    // The workspace JSON does not cover every review, call, history or receipt.
    // Compare all original table rows including their implicit order.
    final tables = db.select(
      "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'",
    );
    checkedTables = tables.length;
    for (final table in tables) {
      final name = table['name'] as String;
      check(RegExp(r'^[a-z_]+[0-9_]*$').hasMatch(name), '表名异常');
      final query = 'SELECT rowid,* FROM "$name" ORDER BY rowid';
      String rows(Database d) =>
          jsonEncode([for (final r in d.select(query)) r.values.toList()]);
      check(rows(db) == rows(migrated), '迁移后旧表内容或顺序变化 $name');
    }
    db.dispose();
    final restored = stage.createTempSync('restore-');
    final dest = Directory('${restored.path}/store-v3')..createSync();
    File(
      '${backup.path}/library.sqlite',
    ).copySync('${dest.path}/library.sqlite');
    final read = await legacy('read', restored);
    check(
      read.exitCode == 0 && read.stdout.toString().trim() == original,
      '用旧程序还原备份失败',
    );
  }
  migrated.dispose();
  stdout.writeln(
    jsonEncode({
      'source': 'v0.3.0',
      'backupCount': stages.length,
      'uncheckpointedWal': true,
      'backupsRestored': true,
      'oldTablesCompared': checkedTables,
      'rollbackReadable': true,
      'snapshotsEqual': true,
      'oldWriterRejected': true,
      'repeatedUpgrade': false,
    }),
  );
}
