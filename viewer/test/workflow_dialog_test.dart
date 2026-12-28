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
      title: '作品',
      documents: [],
      chapters: [],
      proposals: [],
      memories: [],
      receipts: {},
    ),
    'fixture',
  );
}

void main() {
  late List<Json> calls, actions;
  Future<void> mount(
    WidgetTester tester, {
    String? proposal,
    bool wrong = false,
  }) async {
    calls = [];
    actions = [];
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    Json? task;
    final client = MockClient((r) async {
      final q = r.url.queryParameters;
      if (r.method == 'POST') {
        final req = jsonDecode(r.body) as Json;
        calls.add(req);
        final kind = req['kind'];
        if (kind == 'resume') {
          task!['steps'].last['status'] = 'completed';
          task!['steps'].last['attempts'] = 2;
          task!['steps'].last['output'] = {
            'notes': [
              {'quote': '候选', 'note': '文笔建议'},
            ],
          };
        } else {
          final plan = kind == 'plan';
          task = {
            'id': req['id'],
            'revision': 7,
            'kind': kind,
            'provider': 'fixture',
            'request': req,
            if (!plan) ...{
              'decision': 'pending',
              'proposal': 'p',
              'candidate': '候选',
            },
            'steps': [
              if (plan)
                {
                  'role': 'plan',
                  'status': 'completed',
                  'attempts': 1,
                  'output': {
                    'plans': [
                      {
                        'title': '假死',
                        'version': 'fake',
                        'first': 30,
                        'requires': '伏笔',
                        'outcomes': ['主角误信'],
                      },
                    ],
                  },
                }
              else ...[
                if (kind == 'write')
                  {'role': 'write', 'status': 'completed', 'attempts': 1},
                for (final role in req['options']['reviews'])
                  {
                    'role': role,
                    'status': role == 'style' ? 'interrupted' : 'completed',
                    'attempts': 1,
                    if (role != 'style')
                      'output': {
                        'notes': [
                          {'quote': '候选', 'note': '核对知情'},
                        ],
                      },
                  },
              ],
            ],
          };
        }
      }
      final id = r.method == 'POST' ? task!['id'] : q['task'];
      return http.Response.bytes(
        utf8.encode(
          jsonEncode({
            'apiVersion': 3,
            'revision': calls.isEmpty ? 7 : 8,
            'work': wrong ? 'other' : 'w',
            'task': id,
            'count': 0,
            'covered': 0,
            'runs': [?task],
            'selected': [if (actions.isNotEmpty) 'fake'],
          }),
        ),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    final gateway = ScopedGateway(
      endpoint: Uri.parse('http://localhost'),
      token: 'session',
      client: client,
    );
    final owner = WorkspaceController(_Host())
      ..details = WorkDetails(gateway, 'w', {}, {}, null)
      ..submitStory = (op, payload, revision) async {
        actions.add({'op': op, 'revision': revision, ...payload});
        if (op == 'rejectProposal') task!['decision'] = 'rejected';
        return null;
      };
    addTearDown(owner.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WorkflowDialog(owner: owner, proposal: proposal),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, String label) async {
    final f = find.text(label).last;
    await t.ensureVisible(f);
    await t.pumpAndSettle();
    await t.tap(f);
    await t.pumpAndSettle();
  }

  testWidgets('窄屏只推演不选版，作者确认后只发出选用命令', (t) async {
    await mount(t);
    await t.enterText(find.byType(TextField).first, '30');
    await t.enterText(find.byType(TextField).last, '假死');
    await tap(t, '生成候选规划');
    expect(calls.single['options'], {
      'first': 30,
      'count': 1,
      'instruction': '假死',
    });
    expect(actions, isEmpty);
    await tap(t, '假死');
    await tap(t, '选用此关键点');
    expect(actions.single, {
      'op': 'choosePlan',
      'revision': 8,
      'version': 'fake',
    });
    expect(find.text('已选用'), findsOneWidget);
  });
  testWidgets('独立选择双审，恢复使用同一任务且不重送生成指令', (t) async {
    await mount(t);
    await tap(t, '起草下一章');
    await t.enterText(find.byType(TextField).first, '到码头');
    await tap(t, '一致性审查');
    await tap(t, '文笔审查');
    await tap(t, '生成正文提案');
    expect(calls.single['options']['reviews'], ['continuity', 'style']);
    expect(find.text('核对知情'), findsOneWidget);
    await tap(t, '仅继续未完成步骤');
    expect(calls.last, {
      'kind': 'resume',
      'id': calls.first['id'],
      'work': 'w',
      'revision': 8,
      'options': {},
    });
    expect(find.text('文笔建议'), findsOneWidget);
    expect(actions, isEmpty);
    await tap(t, '拒绝提案');
    expect(actions.single['op'], 'rejectProposal');
    expect(find.text('已拒绝，正文与记忆不变。'), findsOneWidget);
  });
  testWidgets('已有提案可以单独核对一致性，无依据时提示作者', (t) async {
    await mount(t, proposal: 'p');
    await tap(t, '开始审查');
    expect(calls.single['kind'], 'review');
    expect(calls.single['options'], {
      'proposalId': 'p',
      'reviews': ['continuity'],
    });
    expect(find.textContaining('未引用前文证据'), findsOneWidget);
  });
  testWidgets('错误作品的进度不能展示或操作', (t) async {
    await mount(t, wrong: true);
    expect(find.text('创作任务来源不匹配。'), findsOneWidget);
    expect(find.text('生成候选规划'), findsNothing);
  });

  testWidgets('规划中的远期揭示与下一章生成要求各自保存', (t) async {
    await mount(t);
    await t.enterText(find.byType(TextField).last, '第八章才揭示身份');
    await tap(t, '起草下一章');
    expect(find.text('第八章才揭示身份'), findsNothing);
    await t.enterText(find.byType(TextField).first, '写第一章');
    await tap(t, '只推演规划');
    expect(find.text('第八章才揭示身份'), findsOneWidget);
    await tap(t, '起草下一章');
    await tap(t, '生成正文提案');
    expect(calls.single['options'], {'instruction': '写第一章', 'reviews': []});
  });
}
