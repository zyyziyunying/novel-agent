import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:novel_workbench/src/controller.dart';
import 'package:novel_workbench/src/gateway.dart';
import 'package:novel_workbench/src/impact_dialog.dart';
import 'package:novel_workbench/src/library_gateway.dart';

void main() {
  late List<Json> writes, analysis;
  Future<void> mount(
    WidgetTester tester, {
    String? trial,
    double width = 1024,
  }) async {
    writes = [];
    analysis = [];
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size(width, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final endpoint = Uri.parse('http://localhost');
    final mock = MockClient((r) async {
      final id = r.url.queryParameters['trial'];
      final plan = <String, dynamic>{
        'version': 'fake',
        'title': '假死',
        'first': 30,
        'target': 'plan:fake',
        'outcomes': [],
        'requires': '有人掩护',
        'checks': [],
        'status': 'missing',
      };
      final data = <String, dynamic>{
        'apiVersion': 3,
        'revision': 7,
        'covered': 1,
        'work': 'w',
        'trial': id,
        'blockers': [],
        'chapters': [
          {
            'number': 1,
            'head': 'v2',
            'node': 'n',
            'verified': false,
            'review': 1,
          },
        ],
        'events': [
          for (final (i, word) in ['证词', '转述'].indexed)
            {
              'number': 1,
              'version': 'v2',
              'anchor': 'e$i',
              'fact': 'f$i',
              'proof': 'p$i',
              'start': i * 3,
              'end': i * 3 + 2,
              'text': word,
              'label': '事实$word',
              'operation': 'set',
              'checks': [],
            },
        ],
        'conditions': [
          {
            'target': 'e1',
            'source': 'f0',
            'type': 'cause',
            'mode': 'present',
            'id': 'edge',
            'label': '知情',
            'origin': 'agent',
            'status': 'candidate',
          },
        ],
        'reviews': [
          if (!writes.any((e) => e['op'] == 'resolveImpact'))
            {
              'id': 'issue',
              'version': 'v1',
              'current': 'v2',
              'number': 1,
              'reason': '前提失效',
              'checks': [],
            },
        ],
        'changes': [],
        'plans': [],
        'related': [if (id != null) plan],
        'versions': [
          {'selected': false, 'plan': plan},
        ],
      };
      if (r.method == 'POST') {
        final input = jsonDecode(r.body) as Json;
        analysis.add(input);
        data.addAll({
          ...input,
          'units': 98,
          'advice': '建议补一段证词',
          'input': input,
          'usage': {},
        });
      }
      return http.Response.bytes(
        utf8.encode(jsonEncode(data)),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    final gateway = ScopedGateway(
      endpoint: endpoint,
      token: 'session',
      client: mock,
    );
    final owner =
        WorkspaceController(
            HttpNovelGateway(
              endpoint: endpoint,
              token: 'session',
              client: mock,
            ),
          )
          ..details = WorkDetails(gateway, 'w', {}, {}, null)
          ..submitStory = (op, payload, revision) async {
            writes.add({'op': op, 'revision': revision, ...payload});
            return null;
          };
    addTearDown(owner.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ImpactDialog(
            owner: owner,
            number: trial == null ? 1 : 30,
            trial: trial,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, String label) async {
    final target = find.text(label).last;
    await t.ensureVisible(target);
    await t.pumpAndSettle();
    await t.tap(target);
    await t.pumpAndSettle();
  }

  testWidgets('窄屏试算不写入，明确请求才发模型，退出或忽略不切换版本', (t) async {
    await mount(t, trial: 'fake', width: 390);
    expect(find.text('第 30 章 · 假死'), findsOneWidget);
    expect(analysis, isEmpty);
    await tap(t, '请模型检查铺垫与后续条件');
    expect(analysis.single, {
      'number': 30,
      'revision': 7,
      'trial': 'fake',
      'work': 'w',
    });
    expect(find.text('建议补一段证词'), findsOneWidget);
    await tap(t, '忽略建议');
    await tap(t, '结束试算');
    expect(find.text('选用试算版本'), findsNothing);
    expect(writes, isEmpty);
  });
  testWidgets('修订后复查须填写理由，逐项提交并刷新', (t) async {
    await mount(t);
    expect(find.textContaining('请按当前版本 v2'), findsOneWidget);
    await tap(t, '记录复查结论');
    await tap(t, '仅完成此项');
    expect(writes, isEmpty);
    await t.enterText(find.byType(TextField), ' 已补独立证词 ');
    await tap(t, '仅完成此项');
    expect(writes.single, {
      'op': 'resolveImpact',
      'revision': 7,
      'id': 'issue',
      'reason': '已补独立证词',
    });
    expect(find.text('未决复查 · 0 项'), findsOneWidget);
  });
  testWidgets('作者可以拒绝候选，并要求特定原文途径', (t) async {
    await mount(t);
    await tap(t, '事实与依赖');
    await tap(t, '事实转述');
    await tap(t, '拒绝候选');
    expect(writes.single, {
      'op': 'decideCondition',
      'revision': 7,
      'id': 'edge',
      'accept': false,
    });
    await tap(t, '为事件指定依赖');
    await tap(t, '需要该事实');
    await tap(t, '必须来自此处');
    await tap(t, '依据');
    await tap(t, '第 1 章 · 事实证词 · 证词');
    await tap(t, '保存依赖');
    expect(writes.last, {
      'op': 'addCondition',
      'revision': 7,
      'target': 'e1',
      'source': 'p0',
      'mode': 'via',
      'type': 'cause',
    });
    expect(analysis, isEmpty);
  });

  testWidgets('选用试算候选只提交一次选版命令', (t) async {
    await mount(t, trial: 'fake');
    await tap(t, '选用试算版本');
    expect(writes.single, {
      'op': 'choosePlan',
      'revision': 7,
      'version': 'fake',
    });
    expect(analysis, isEmpty);
    expect(find.text('结束试算'), findsNothing);
  });
}
