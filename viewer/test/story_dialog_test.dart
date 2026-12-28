import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:novel_workbench/src/library_controller.dart';
import 'package:novel_workbench/src/library_gateway.dart';
import 'package:novel_workbench/src/library_workbench.dart';

void main() {
  late List<LibraryCommand> commands;
  late List<Uri> reads;
  Future<void> mount(
    WidgetTester tester, {
    bool withText = false,
    double width = 1440,
  }) async {
    commands = [];
    reads = [];
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size(width, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    var revision = 1;
    final plans = <Json>[];
    const evidence = {'text': '交信', 'start': 2, 'end': 4};
    final node = {
      'number': 1,
      'basis': {
        'id': 'node',
        'workId': 'a',
        'chapterId': 'c',
        'versionId': 'v1',
        'ruleVersion': '1',
        'previousId': null,
        'dependencies': [],
        'evidence': [evidence],
      },
      'events': [
        {
          'subject': '信封',
          'property': '持有者',
          'value': '阿岚',
          'actors': ['林舟', '阿岚'],
          'observer': null,
          'operation': 'set',
          'evidence': evidence,
          'dependencies': [],
        },
      ],
    };
    final gateway = ScopedGateway(
      endpoint: Uri.parse('http://localhost'),
      token: 'session',
      client: MockClient((r) async {
        final q = r.url.queryParameters;
        reads.add(r.url);
        http.Response ok(Json data) => http.Response.bytes(
          utf8.encode(
            jsonEncode({'apiVersion': 3, 'revision': revision, ...data}),
          ),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
        switch (r.url.path) {
          case '/v3/index':
            return ok({
              'provider': 'fixture/local',
              'resourcesRevision': 0,
              'empty': [],
              'works': [
                {
                  'id': 'a',
                  'title': '来信',
                  'knowledgeLinks': [],
                  'memoryId': null,
                  'covered': withText ? 1 : 0,
                  'chapters': [
                    if (withText)
                      {
                        'id': 'c',
                        'number': 1,
                        'title': '交接',
                        'needsReview': false,
                        'head': 'v1',
                        'versions': ['v1'],
                      },
                  ],
                  'proposals': [],
                },
              ],
            });
          case '/v3/resources':
            return ok({
              'resourcesRevision': 0,
              'libraries': [],
              'discussions': {},
              'receipts': {},
            });
          case '/v3/chapter':
            return ok({...q, 'body': '🚢交信。'});
          case '/v3/story':
            return ok({
              'work': 'a',
              'number': int.parse(q['number']!),
              'covered': withText ? 1 : 0,
              'plans': plans,
              'bound': [],
              'history': [],
              'node': withText ? node : null,
              'state': [
                if (withText)
                  {
                    'subject': '信封',
                    'property': '持有者',
                    'value': '阿岚',
                    'chapterId': 'c',
                    'number': 1,
                    'versionId': 'v1',
                    'evidence': evidence,
                  },
              ],
            });
          case '/v3/action':
            final c = LibraryCommand.fromV3(jsonDecode(r.body));
            commands.add(c);
            switch (c.operation) {
              case 'savePlan':
                plans.add({
                  'plan': c.payload,
                  'status': 'candidate',
                  'progress': 'pending',
                  'links': [],
                });
              case 'choosePlan':
                plans.single['status'] = 'selected';
              case 'archivePlan':
                plans.single['status'] = 'archived';
              default:
                throw StateError(c.operation);
            }
            revision++;
            return ok({
              'requestId': c.requestId,
              'receipt': BoundReceipt(
                fingerprint: c.fingerprint,
                revision: revision,
                target: c.target,
              ).toJson(),
            });
          default:
            throw StateError(r.url.path);
        }
      }),
    );
    final controller = LibraryController(gateway);
    addTearDown(controller.dispose);
    expect(await controller.load(), true);
    await tester.pumpWidget(
      MaterialApp(home: LibraryWorkbench(controller: controller)),
    );
    await tester.pumpAndSettle();
    if (width < 1120) {
      await tester.tap(find.byTooltip('知识库与写作助手'));
      await tester.pumpAndSettle();
    }
    await tester.tap(find.text('剧情规划与记忆'));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String label) async {
    final f = find.text(label).last;
    await tester.ensureVisible(f);
    await tester.tap(f);
    await tester.pumpAndSettle();
  }

  testWidgets('空作品规划未来章，保存候选、选择和归档不产生正文请求', (tester) async {
    await mount(tester);
    await tap(tester, '新建关键点');
    await tap(tester, '保存候选');
    expect(find.textContaining('请填写关键点'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('关键点')), '来信揭名');
    await tester.enterText(find.byKey(const ValueKey('预期结果（每行一项）')), '拆信\n揭名');
    await tap(tester, '保存候选');
    expect(commands.single.payload['outcomes'], ['拆信', '揭名']);
    await tap(tester, '来信揭名');
    await tap(tester, '选用此版');
    expect(find.textContaining('已选定'), findsOneWidget);
    if (find.text('归档').evaluate().isEmpty) await tap(tester, '来信揭名');
    await tap(tester, '归档');
    expect(find.textContaining('已归档'), findsOneWidget);
    expect(commands.map((c) => c.operation), [
      'savePlan',
      'choosePlan',
      'archivePlan',
    ]);
    expect(reads.any((u) => u.path == '/v3/chapter'), false);
  });

  testWidgets('紧凑面板可以进入规划、编辑下一版和取消操作', (tester) async {
    await mount(tester, width: 390);
    await tap(tester, '新建关键点');
    await tester.enterText(find.byKey(const ValueKey('关键点')), '未来目标');
    await tester.enterText(find.byKey(const ValueKey('预期结果（每行一项）')), '揭名');
    await tap(tester, '保存候选');
    await tap(tester, '未来目标');
    await tap(tester, '调整或延后');
    await tester.enterText(find.byKey(const ValueKey('目标章号')), '14');
    await tap(tester, '取消');
    expect(commands.length, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('从计划外事件和章末状态定位指定正文版本与 UTF-16 引文', (tester) async {
    await mount(tester, withText: true);
    await tap(tester, '实际事件');
    expect(find.textContaining('计划外或尚未关联'), findsOneWidget);
    await tap(tester, '信封 · 持有者 · 阿岚');
    expect(reads.last.queryParameters, {
      'work': 'a',
      'chapter': 'c',
      'version': 'v1',
    });
    expect(find.textContaining('[2, 4)'), findsOneWidget);
    expect(find.text('🚢交信。'), findsWidgets);
    await tap(tester, '关闭');
    await tap(tester, '章末状态');
    expect(find.text('客观 · 信封 · 持有者'), findsOneWidget);
    expect(commands, isEmpty);
  });
}
