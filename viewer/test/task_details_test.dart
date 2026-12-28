import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:novel_workbench/src/library_gateway.dart';
import 'package:novel_workbench/src/task_details.dart';
import 'package:novel_workbench/src/workbench.dart';

void main() {
  late ScopedGateway gateway;
  late List<Uri> requests;
  setUp(() {
    requests = [];
    gateway = ScopedGateway(
      endpoint: Uri.parse('http://localhost'),
      token: 'session',
      client: MockClient((r) async {
        requests.add(r.url);
        final query = r.url.queryParameters;
        final input = {
          'workId': 'w',
          'until': 1,
          'memory': {'id': 'n'},
          'viewpoint': '林舟',
          'acceptedChapters': [
            {
              'number': 1,
              'chapterId': 'c1',
              'versionId': 'v1',
              'body': '来信',
              'start': 1,
              'end': 3,
            },
          ],
        };
        final data = <String, dynamic>{
          'revision': 2,
          'apiVersion': 3,
          'work': 'w',
        };
        if (r.url.path == '/v3/task') {
          data.addAll({
            'request': 'r',
            'snapshot': {
              'basis': {
                'workId': 'w',
                'revision': 1,
                'chapterHeads': {'c1': 'v1'},
                'documents': [],
              },
              'id': 'fixed',
              'request': 'r',
              'operation': 'proposeChapter',
              'number': 2,
              'until': 1,
              'node': 'n',
              'plans': [],
              'policy': 'test',
              'selection': {
                'units': 81,
                'usage': {},
                'input': {
                  ...input,
                  'knowledgeCatalog': [],
                  'evidenceCatalog': [],
                },
              },
              'generation': {
                'units': 120,
                'usage': {},
                'input': {
                  ...input,
                  'readDocuments': [],
                  'knowledgeDocuments': [],
                },
              },
              'provider': 'fixture',
              'instruction': '继续调查',
              'warnings': ['缺少摘要'],
              'reads': [
                {
                  'kind': 'chapter',
                  'reason': '截止章末尾',
                  'number': 1,
                  'versionId': 'v1',
                  'start': 1,
                  'end': 3,
                  'localUnits': 3,
                },
              ],
            },
            'attempts': [
              {
                'attempt': 1,
                'usage': {'inputTokens': 20},
              },
            ],
          });
        } else {
          expect(r.url.path, '/v3/point');
          data.addAll({
            'until': 1,
            'viewpoint': query['viewpoint'],
            'facts': [
              {
                'subject': '信封',
                'property': '署名',
                'value': '模糊',
                'number': 1,
                'evidence': {'text': '看不清'},
              },
            ],
          });
        }
        return http.Response.bytes(
          utf8.encode(jsonEncode(data)),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );
  });
  tearDown(() => gateway.close());
  testWidgets('作者在窄屏核对局部读取和两步输入，拒绝错配的快照', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 800);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TaskDetails(
            gateway: gateway,
            work: 'w',
            request: 'r',
            id: 'fixed',
          ),
        ),
      ),
    );
    await tester.tap(find.text('查看实际输入与补读记录'));
    await tester.pumpAndSettle();
    expect(find.textContaining('人物视角'), findsNothing);
    expect(find.textContaining('林舟'), findsOneWidget);
    expect(find.text('选材 1 次 · 生成尝试 1 次'), findsOneWidget);
    expect(find.text('缺少摘要'), findsOneWidget);
    expect(find.textContaining('[1, 3)'), findsOneWidget);
    final step = find.text('生成 · 120 UTF-16');
    await tester.ensureVisible(step);
    await tester.tap(step);
    await tester.pumpAndSettle();
    expect(find.textContaining('来信'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await expectLater(
      gateway.taskDetails('w', 'r', id: 'other'),
      throwsA(anything),
    );
  });
  testWidgets('角色查询发送指定时点、视角和对象，不发起写作', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PointQuery(
            details: WorkDetails(gateway, 'w', {}, {}, null),
            until: 1,
          ),
        ),
      ),
    );
    await tester.enterText(find.byType(TextField).first, '林舟');
    await tester.enterText(find.byType(TextField).at(1), '信封');
    await tester.tap(find.text('查询已保存状态 · 不调用模型'));
    await tester.pumpAndSettle();
    expect(requests.single.queryParameters, {
      'work': 'w',
      'until': '1',
      'viewpoint': '林舟',
      'subject': '信封',
    });
    expect(find.text('信封 · 署名 · 模糊'), findsOneWidget);
  });
  testWidgets('起草时明确使用已保存版本和本次禁用词', (tester) async {
    Json? payload;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                payload = await askInstruction(
                  context,
                  '起草',
                  '继续调查',
                  scoped: true,
                );
              },
              child: const Text('开始'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('开始'));
    await tester.pumpAndSettle();
    expect(find.textContaining('未保存草稿不发送'), findsOneWidget);
    await tester.enterText(find.byType(TextField).at(1), '林舟');
    await tester.enterText(find.byType(TextField).at(2), '陈默');
    await tester.tap(find.text('生成提案'));
    await tester.pumpAndSettle();
    expect(payload, {
      'instruction': '继续调查',
      'viewpoint': '林舟',
      'withhold': '陈默',
    });
  });
}
