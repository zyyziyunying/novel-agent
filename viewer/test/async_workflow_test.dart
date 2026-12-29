import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:novel_workbench/src/controller.dart';
import 'package:novel_workbench/src/gateway.dart';
import 'package:novel_workbench/src/library_gateway.dart';
import 'package:novel_workbench/src/workflow_dialog.dart';

import 'support/model_settings_gateway.dart';

class _Host implements NovelGateway {
  @override
  void close() {}

  @override
  Future<WorkspaceResult> execute(NovelCommand command) =>
      throw UnimplementedError();

  @override
  Future<WorkspaceResult> load() async => WorkspaceResult(
    Workspace(
      revision: 8,
      title: '渡口',
      documents: [],
      chapters: [],
      proposals: [],
      memories: [],
      receipts: {},
    ),
    'fixture/local',
  );
}

class _Server {
  bool active = true;
  bool offline = false;
  int posts = 0;
  bool stalePreview = false;
  Json? request;
  Completer<void>? poll, response;
  final reads = <String?>[];

  Future<http.Response> handle(http.Request r) async {
    final query = r.url.queryParameters;
    final post = r.method == 'POST';
    final running = active;
    expect(r.url.path, '/v3/workflow');
    if (post) {
      expect(query['async'], 'true');
      posts++;
      request = jsonDecode(r.body) as Json;
      if (stalePreview) {
        return http.Response(
          '{"code":"preview_conflict","message":"refresh"}',
          409,
        );
      }
      if (response != null) {
        await response!.future;
        throw http.ClientException('lost acknowledgement');
      }
    } else {
      reads.add(query['task']);
      expect(query.containsKey('async'), false);
      expect(query['work'], 'w');
      if (offline) throw http.ClientException('offline');
      if (poll != null && query['task'] != null) await poll!.future;
    }
    final task = post ? request!['id'] : query['task'];
    final body = {
      'apiVersion': 3,
      'revision': running ? 7 : 8,
      'work': 'w',
      'task': task,
      'count': 0,
      'covered': 0,
      'runs': [
        if (request != null)
          {
            'active': running,
            'id': request!['id'],
            'revision': 7,
            'kind': request!['kind'],
            'provider': 'fixture/local',
            if (task != null) 'request': request,
            if (!running) ...{
              'proposal': 'unique-proposal',
              'decision': 'pending',
              'candidate': '渡口唯一一份候选',
            },
            'steps': [
              {
                'role': request!['kind'] == 'review' ? 'continuity' : 'write',
                'status': running ? 'running' : 'completed',
                'attempts': 1,
              },
            ],
          },
      ],
    };
    return http.Response.bytes(
      utf8.encode(jsonEncode(body)),
      post ? 202 : 200,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );
  }
}

void main() {
  late WorkspaceController owner;
  late _Server server;

  void connect() {
    final gateway = ModelSettingsGateway(client: MockClient(server.handle));
    addTearDown(gateway.close);
    owner.details = WorkDetails(gateway, 'w', {}, {}, null);
  }

  Future<void> mount(WidgetTester t, {bool reconnect = false}) async {
    if (!reconnect) {
      server = _Server();
      owner = WorkspaceController(_Host())..provider = 'fixture/local';
      addTearDown(owner.dispose);
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(390, 844);
      addTearDown(t.view.resetDevicePixelRatio);
      addTearDown(t.view.resetPhysicalSize);
    }
    connect();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(body: WorkflowDialog(owner: owner)),
      ),
    );
    await t.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, String label) async {
    final f = find.text(label).last;
    await t.ensureVisible(f);
    await t.pumpAndSettle();
    await t.tap(f);
    await t.pumpAndSettle();
  }

  Future<void> start(WidgetTester t) async {
    await tap(t, '起草下一章');
    await t.enterText(find.byType(TextField).first, '写渡口');
    final send = find.text('生成正文提案');
    await t.ensureVisible(send);
    await t.tap(send);
    await t.pump();
    await t.pump();
  }

  testWidgets('预览冲突保留调整，重新核对再提交，换设置重审只关联原提案', (t) async {
    await mount(t);
    final gateway = owner.details!.gateway as ModelSettingsGateway;
    await tap(t, '起草下一章');
    await t.enterText(find.byType(TextField).first, '写渡口');
    await tap(t, '参数预览与临时调整');
    await tap(t, '高');
    await tap(t, '使用本次设置');
    expect(server.posts, 0);
    expect(gateway.commands, isEmpty);
    server.stalePreview = true;
    gateway.revision++;
    await tap(t, '生成正文提案');
    expect(find.textContaining('已保留本次调整'), findsOneWidget);
    expect(find.text('写渡口'), findsOneWidget);
    expect(server.request!['modelSettings']['configRevision'], 0);
    server.stalePreview = false;
    server.active = false;
    await tap(t, '重新预览参数');
    await tap(t, '使用本次设置');
    await tap(t, '生成正文提案');
    final first = server.request!;
    expect(first['modelSettings']['configRevision'], 1);
    expect(
      first['modelSettings']['temporary']['roles']['write']['thinking'],
      'high',
    );
    await tap(t, '换设置重审原提案');
    await tap(t, '低');
    await tap(t, '使用本次设置');
    expect(server.posts, 2);
    await tap(t, '新建并执行');
    final second = server.request!;
    expect(second['previousTask'], first['id']);
    expect(second['id'], isNot(first['id']));
    expect(second['kind'], 'review');
    expect(second['options'], {
      'proposalId': 'unique-proposal',
      'reviews': ['continuity'],
    });
    expect(second['modelSettings']['temporary']['roles'], {
      'continuity': {'thinking': 'low'},
    });
    expect(gateway.commands, isEmpty);
    expect(server.posts, 3);
  });

  testWidgets('超出 110 秒后仅按 ID 读取进度，候选只出现一份', (t) async {
    await mount(t);
    await start(t);
    expect(find.textContaining('已受理'), findsOneWidget);
    expect(find.text('仅继续未完成步骤'), findsNothing);
    await t.pump(const Duration(seconds: 111));
    await t.pump();
    expect(server.posts, 1);
    // 55 completed polls in 111 virtual seconds, all pinned to the accepted ID.
    expect(server.reads, [null, ...List.filled(55, server.request!['id'])]);
    server.active = false;
    await t.pump(const Duration(seconds: 2));
    await t.pumpAndSettle();
    expect(find.textContaining('已受理'), findsNothing);
    await tap(t, '查看正文候选');
    expect(find.text('渡口唯一一份候选'), findsOneWidget);
    await tap(t, '刷新');
    expect(server.posts, 1);
    expect(server.reads.skip(1), everyElement(server.request!['id']));
  });

  testWidgets('POST 应答丢失且查询失败，重连后只读查询原任务，禁止自动重发', (t) async {
    await mount(t);
    server.response = Completer<void>();
    await start(t);
    server.offline = true;
    server.response!.complete();
    await t.pumpAndSettle();
    expect(find.textContaining('受理状态未知'), findsOneWidget);
    expect(find.text('写渡口'), findsOneWidget);
    expect(server.posts, 1);
    expect(server.reads, [null, server.request!['id']]);
    await t.pumpWidget(const SizedBox());
    server.active = false;
    server.offline = false;
    await mount(t, reconnect: true);
    await tap(t, '查看正文候选');
    expect(find.text('渡口唯一一份候选'), findsOneWidget);
    expect(server.posts, 1);
    expect(server.reads, [null, server.request!['id'], server.request!['id']]);
  });

  testWidgets('已受理任务断连后重开，按原编号找回唯一产物', (t) async {
    await mount(t);
    await start(t);
    server.offline = true;
    await t.pump(const Duration(seconds: 2));
    await t.pumpAndSettle();
    expect(find.textContaining('暂时无法读取进度'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
    server.active = false;
    server.offline = false;
    await mount(t, reconnect: true);
    await tap(t, '查看正文候选');
    expect(find.text('渡口唯一一份候选'), findsOneWidget);
    expect(server.posts, 1);
    expect(server.reads, [null, server.request!['id'], server.request!['id']]);
  });

  testWidgets('离开详情后迟到的轮询不覆盖创作要求，也不再触发查询', (t) async {
    await mount(t);
    await start(t);
    server.poll = Completer<void>();
    await t.pump(const Duration(seconds: 2));
    await tap(t, '任务列表');
    await t.enterText(find.byType(TextField).first, '稍后再写');
    server.poll!.complete();
    await t.pumpAndSettle();
    await t.pump(const Duration(seconds: 10));
    expect(find.text('稍后再写'), findsOneWidget);
    expect(find.textContaining('已受理'), findsNothing);
    expect(server.posts, 1);
    expect(server.reads, [null, server.request!['id'], null]);
  });
}
