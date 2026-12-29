import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:novel_workbench/src/gateway.dart';
import 'package:novel_workbench/src/library_controller.dart';
import 'package:novel_workbench/src/library_gateway.dart';
import 'package:novel_workbench/src/library_workbench.dart';
import 'support/model_settings_gateway.dart';

http.Response ok(Json data, {int status = 200}) => http.Response.bytes(
  utf8.encode(jsonEncode({'apiVersion': 3, 'revision': 2, ...data})),
  status,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

void main() {
  testWidgets('直接起草预览只发一次，配置冲突保留要求，丢失响应只查回执', (t) async {
    await t.binding.setSurfaceSize(const Size(1400, 900));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final calls = <LibraryCommand>[];
    var checks = 0;
    final gateway = ModelSettingsGateway(
      client: MockClient((r) async {
        switch (r.url.path) {
          case '/v3/index':
            return ok({
              'resourcesRevision': 0,
              'provider': 'fixture/local',
              'empty': [],
              'works': [
                {
                  'id': 'a',
                  'title': '江船',
                  'knowledgeLinks': [],
                  'memoryId': null,
                  'chapters': [],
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
          case '/v3/action':
            calls.add(LibraryCommand.fromV3(jsonDecode(r.body)));
            if (calls.length == 1) {
              return ok({
                'code': 'input_budget',
                'message': '请缩短输入',
              }, status: 400);
            }
            if (calls.length == 2) {
              return ok({
                'code': 'preview_conflict',
                'message': '请刷新预览',
              }, status: 409);
            }
            throw http.ClientException('lost');
          case '/v3/receipt':
            checks++;
            final c = calls.last;
            expect(r.url.queryParameters['id'], c.requestId);
            return ok({
              'requestId': c.requestId,
              'receipt': BoundReceipt(
                fingerprint: c.fingerprint,
                revision: 2,
                target: c.target,
              ).toJson(),
            });
        }
        throw StateError(r.url.path);
      }),
    );
    final controller = LibraryController(gateway);
    addTearDown(controller.dispose);
    expect(await controller.load(), true);
    await t.pumpWidget(
      MaterialApp(home: LibraryWorkbench(controller: controller)),
    );
    Future<void> tap(String text) async {
      final target = find.text(text).last;
      await t.ensureVisible(target);
      await t.pumpAndSettle();
      await t.tap(target);
      await t.pumpAndSettle();
    }

    await tap('起草第一章');
    await t.enterText(find.widgetWithText(TextField, '作者要求'), '船未靠岸。');
    await tap('生成提案');
    expect(find.text('船未靠岸。'), findsOneWidget);
    expect(calls.single.modelSettings, isNull);
    await tap('参数预览');
    await tap('使用本次设置');
    expect(calls, hasLength(1));
    await tap('生成提案');
    expect(find.text('船未靠岸。'), findsOneWidget);
    expect(find.text('请刷新预览'), findsWidgets);
    gateway.revision++;
    await tap('参数预览');
    await tap('使用本次设置');
    await tap('生成提案');
    expect(calls, hasLength(3));
    expect(calls.skip(1).map((c) => c.modelSettings!.data['configRevision']), [
      0,
      1,
    ]);
    expect(calls.last.payload, {'instruction': '船未靠岸。'});
    expect(calls.last.target.workId, 'a');
    expect(checks, 1);
    expect(controller.hasPending, false);
    expect(find.text('生成提案'), findsNothing);
  });

  for (final found in [false, true]) {
    test('简介响应丢失只按原编号查询，找到结果 $found', () async {
      final log = <String>[];
      String? id;
      final request = <String, dynamic>{
        'kind': 'document',
        'library': 'lib',
        'document': 'd',
        'version': 'v',
      };
      final gateway = ScopedGateway(
        endpoint: Uri.parse('http://localhost'),
        token: 'test',
        client: MockClient((r) async {
          log.add('${r.method} ${r.url.path}');
          if (r.method == 'POST') {
            id = r.url.queryParameters['requestId'];
            expect(id, isNotEmpty);
            expect(jsonDecode(r.body), request);
            throw http.ClientException('lost');
          }
          expect(r.url.queryParameters, {'work': 'a', 'request': id});
          return ok({
            'work': 'a',
            'requestId': id,
            'bindingId': 'b',
            'result': found ? {...request, 'text': '候选'} : null,
          });
        }),
      );
      addTearDown(gateway.close);
      final response = gateway.deriveResult(request, documentWork: 'a');
      if (found) {
        expect((await response)['text'], '候选');
      } else {
        await expectLater(
          response,
          throwsA(
            isA<GatewayFailure>().having((f) => f.uncertain, 'uncertain', true),
          ),
        );
      }
      expect(log, ['POST /v3/derive', 'GET /v3/model-result']);
    });
  }
}
