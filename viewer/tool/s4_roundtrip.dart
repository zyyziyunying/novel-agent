// Run from the repository root. Both agents use a fresh synthetic workspace.
// The helper strips provider credentials even when a parent shell has them.
import 'dart:convert';
import 'dart:io';

import 'package:novel_contracts/novel_contracts.dart';
import 'package:novel_workbench/src/gateway.dart';
import 'package:novel_workbench/src/library_gateway.dart';

import '../../agent/test/support/library_commands.dart';
import '../../agent/test/support/library_server.dart';

const _a = 'work-a', _b = 'work-b', _task = 's4-workflow';

void _check(bool condition, String message) {
  if (!condition) throw StateError(message);
}

ScopedGateway _client(LibraryAgentProcess agent) => ScopedGateway(
  endpoint: Uri.parse('http://127.0.0.1:${agent.port}'),
  token: agent.token,
);

Future<void> _configure(ScopedGateway first, ScopedGateway second) async {
  final original = await first.modelSettings();
  _check(
    original.data['mode'] == 'fixture' && original.data['configRevision'] == 0,
    '需要空的演示工作区',
  );
  final saved = await first.changeSettings(
    SettingsChange.fromJson({
      'action': 'save',
      'requestId': 'profile',
      'expectedConfigRevision': 0,
      'profile': 's4',
      'name': '演练方案',
      'parent': compatibilityVersion,
      'overrides': {
        'roles': {
          'write': {'temperature': 0.65},
        },
      },
    }),
  );
  _check(saved.data['activeVersion'] == compatibilityVersion, '保存不应自动启用');
  await first.changeSettings(
    SettingsChange.fromJson({
      'action': 'activate',
      'requestId': 'activate',
      'expectedConfigRevision': 1,
      'version': saved.selected.id,
    }),
  );
  final left = await first.modelSettings(work: _a);
  final right = await second.modelSettings(work: _a);
  SettingsChange patch(String id, SettingsCatalog page, String mode) =>
      SettingsChange.fromJson({
        'action': 'setWork',
        'requestId': id,
        'work': _a,
        'expectedConfigRevision': page.data['configRevision'],
        'overrides': {
          'roles': {
            'plan': {'thinking': mode},
          },
        },
      });
  final edit = patch('first', left, 'high');
  await first.changeSettings(edit);
  try {
    await second.changeSettings(patch('second', right, 'low'));
    throw StateError('第二页覆盖了新配置');
  } on GatewayFailure catch (e) {
    _check(e.code == 'config_revision_conflict' && !e.uncertain, '冲突分类不符');
  }
  _check(
    (await first.changeSettings(edit)).data['configRevision'] == 3,
    '重放重复保存',
  );
  for (final w in [_a, _b]) {
    final q = SettingsPreviewRequest.fromJson({'kind': 'settings', 'work': w});
    final p = await second.previewSettings(q);
    final roles = {for (final r in p.roles) r.role: r.parameters.values};
    _check(
      roles[ModelRole.plan]!['thinking'] == (w == _a ? 'high' : 'off'),
      '作品规划串用',
    );
    _check(roles[ModelRole.write]!['temperature'] == 0.65, '工作区参数失效');
    _check(
      (await second.modelHistory(work: w))['records'].isEmpty,
      '设置或预览产生了调用',
    );
  }
  final current = await second.load();
  _check(current.workspace.revision == 2, '设置更改了业务版本');
}

Future<void> _discuss(ScopedGateway g) async {
  var state = await g.execute(
    command('talk', 2, 'createDiscussion', {
      'id': 'talk',
      'title': '渡口',
      'chapterId': null,
    }, target: CommandTarget.work(_a)),
  );
  for (final deep in [true, false]) {
    final q = SettingsPreviewRequest.fromJson({
      'kind': 'discussion',
      'work': _a,
      if (deep)
        'temporary': {
          'roles': {
            'discussion': {'thinking': 'high'},
          },
        },
    });
    final preview = await g.previewSettings(q);
    final id = deep ? 'deep' : 'normal';
    final cmd = LibraryCommand(
      requestId: id,
      expectedRevision: state.workspace.revision,
      target: CommandTarget.discussion(workId: _a, discussionId: 'talk'),
      operation: 'sendDiscussionMessage',
      payload: {'messageId': 'msg-$id', 'body': '师父在哪里？'},
      modelSettings: deep ? preview.bind(q) : null,
    );
    state = await g.execute(cmd);
    final saved = await g.modelRequest(_a, id);
    _check(
      LibraryCommand.fromV3(saved).fingerprint == cmd.fingerprint,
      '讨论请求身份丢失',
    );
    final latest = (await g.modelHistory(work: _a))['records'].first;
    final binding = await g.modelBinding(latest['id'], work: _a);
    final actual = SettingsPreview.fromJson(binding['preview']);
    _check(
      actual.previewDigest == preview.previewDigest &&
          actual.roles.last.parameters.values['thinking'] ==
              (deep ? 'high' : 'off'),
      '讨论覆盖跨轮残留',
    );
    _check(binding['attempts'].single['role'] == 'discussion', '讨论调用不唯一');
    final replay = await g.execute(cmd);
    _check(replay.workspace.revision == state.workspace.revision, '讨论重放写入');
  }
}

Future<WorkflowRequest> _createTask(ScopedGateway g) async {
  final state = await g.load();
  final q = SettingsPreviewRequest.fromJson({
    'kind': 'write',
    'work': _a,
    'reviews': ['continuity', 'style'],
    'temporary': {
      'roles': {
        'style': {'thinking': 'low'},
      },
    },
  });
  final preview = await g.previewSettings(q);
  final task = WorkflowRequest.fromJson({
    'id': _task,
    'work': _a,
    'kind': 'write',
    'revision': state.workspace.revision,
    'options': {'instruction': '渡口来信', 'reviews': q.data['reviews']},
    'modelSettings': preview.bind(q).data,
  });
  final receipt = await g.workflows(
    _a,
    task: _task,
    command: task,
    asyncRequest: true,
  );
  _check(receipt['runs'].single['active'] == true, '异步受理缺失');
  return task;
}

Future<String> _verify(ScopedGateway g, WorkflowRequest task) async {
  for (var i = 0; i < 100; i++) {
    final row = (await g.workflows(_a, task: _task))['runs'].single;
    if (row['active'] == true) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      continue;
    }
    _check(
      row['steps'].every(
        (s) => s['status'] == 'completed' && s['attempts'] == 1,
      ),
      '未完成起草和双审',
    );
    final origin = await g.modelOrigin(_a, 'proposal', row['proposal']);
    _check(origin?['binding'] == row['binding']['id'], '候选来源不符');
    final binding = await g.modelBinding(
      origin!['binding'],
      work: _a,
      inputs: true,
    );
    final p = SettingsPreview.fromJson(binding['preview']);
    _check(
      p.previewDigest == task.data['modelSettings']['previewDigest'],
      '预览与落库不符',
    );
    _check(
      binding['attempts'].length == 3 &&
          binding['attempts'].every((a) => a['data'] != null),
      '调用输入丢失或重复生成',
    );
    final again = (await g.workflows(
      _a,
      task: _task,
      command: task,
      asyncRequest: true,
    ))['runs'].single;
    _check(again['proposal'] == row['proposal'], '重放没有查回原候选');
    final state = await g.load();
    _check(
      state.workspace.work(_a).proposals.length == 1 &&
          state.workspace.work(_a).chapters.isEmpty,
      '提案重复或污染正式正文',
    );
    final records = (await g.modelHistory(work: _a))['records'] as List;
    _check(
      records.length == 3 &&
          records.expand((r) => r['attempts'] as List).length == 5,
      '查看或重放增加调用',
    );
    _check((await g.modelHistory(work: _b))['records'].isEmpty, '作品历史串用');
    return jsonEncode(sortedJson(binding));
  }
  throw StateError('异步任务未在限时内结束');
}

Future<void> main() async {
  final root = Directory('.local/s4')..createSync(recursive: true);
  final dir = root.createTempSync('gateway-').absolute;
  late WorkflowRequest task;
  late String baseline;
  try {
    for (final fixture in [true, false]) {
      final agent = await LibraryAgentProcess.start(dir, fixture: fixture);
      final first = _client(agent), second = _client(agent);
      try {
        if (fixture) {
          await first.execute(createWork());
          await first.execute(createWork(1, _b));
          await _configure(first, second);
          await _discuss(first);
          task = await _createTask(first);
          baseline = await _verify(second, task);
          stdout.writeln('S4 演示通过 · 两客户端冲突、两作品、两轮讨论、异步起草与双审 · 3 条绑定，5 次演示调用');
        } else {
          final catalog = await first.modelSettings(work: _a);
          _check(
            catalog.data['mode'] == 'offline' &&
                catalog.data['configRevision'] == 3,
            '无模型重启状态错误',
          );
          _check(await _verify(first, task) == baseline, '重启后的调用历史变化');
          stdout.writeln('S4 无模型重启通过 · 原编号查回唯一候选，历史一致，无新增调用');
        }
      } finally {
        first.close();
        second.close();
        await agent.stop();
      }
    }
  } finally {
    dir.deleteSync(recursive: true);
  }
}
