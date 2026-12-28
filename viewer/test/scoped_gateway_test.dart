import 'dart:async';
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
  final body = '${'甲' * 100}已拆信${'乙' * 100}';
  final after = body.replaceFirst('已', '未');
  final field = find.byKey(const ValueKey('body-c'));
  late LibraryController controller;
  late List<Uri> reads;
  late Completer<void> delayed;
  late Completer<void> sent;
  late int revision;
  late LibraryCommand? save;
  late bool corrupt;
  void setupGateway() {
    reads = [];
    revision = 1;
    save = null;
    corrupt = false;
    delayed = Completer();
    sent = Completer();
    final gateway = ScopedGateway(
      endpoint: Uri.parse('http://localhost'),
      token: 'session',
      client: MockClient((request) async {
        expect(request.headers['authorization'], 'Bearer session');
        final uri = request.url;
        reads.add(uri);
        final q = uri.queryParameters;
        http.Response ok(Json data) => http.Response.bytes(
          utf8.encode(
            jsonEncode({'apiVersion': 3, 'revision': revision, ...data}),
          ),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
        switch (uri.path) {
          case '/v3/index':
            return ok({
              'provider': 'fixture/local',
              'resourcesRevision': 1,
              'empty': [],
              'works': [
                for (final id in ['a', 'b'])
                  {
                    'id': id,
                    'title': id,
                    'knowledgeLinks': [],
                    'memoryId': null,
                    'chapters': [
                      {
                        'id': 'c',
                        'number': 1,
                        'title': '章节',
                        'needsReview': false,
                        'head': id == 'a' ? 'v$revision' : 'v1',
                        'versions': [
                          'v0',
                          'v1',
                          if (revision > 1 && id == 'a') 'v2',
                        ],
                      },
                      {
                        'id': 'other',
                        'number': 2,
                        'title': '第二章',
                        'needsReview': false,
                        'head': 'v1',
                        'versions': ['v1'],
                      },
                    ],
                    'proposals': [
                      for (final s in ['accepted', 'rejected'])
                        {
                          'id': s,
                          'title': '记录$s',
                          'status': s,
                          'chapterId': 'c',
                          'baseHeads': {'c': 'v0'},
                          'baseRevision': 0,
                          'provider': 'fixture/local',
                          'context': {},
                          'usage': {},
                        },
                    ],
                  },
              ],
            });
          case '/v3/resources':
            return ok({
              'resourcesRevision': 1,
              'libraries': [],
              'discussions': {},
              'receipts': {},
            });
          case '/v3/chapter':
            return ok({
              ...q,
              'body': q['work'] == 'b'
                  ? '另一作品'
                  : q['version'] == 'v2'
                  ? after
                  : body,
            });
          case '/v3/preview':
            return ok({...q, 'before': body, 'after': after});
          case '/v3/action':
            save = LibraryCommand.fromV3(jsonDecode(request.body));
            revision = 2;
            sent.complete();
            await delayed.future;
            throw http.ClientException('lost');
          case '/v3/receipt':
            return ok({
              'requestId': save!.requestId,
              'receipt': BoundReceipt(
                fingerprint: corrupt ? '0' * 64 : save!.fingerprint,
                revision: 2,
                target: save!.target,
              ).toJson(),
            });
          default:
            throw StateError(uri.path);
        }
      }),
    );
    controller = LibraryController(gateway);
    addTearDown(controller.dispose);
  }

  Future<void> mount(WidgetTester tester) async {
    setupGateway();
    tester.view.physicalSize = const Size(1440, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    expect(await controller.load(), true);
    expect(reads.map((u) => u.path), ['/v3/index', '/v3/resources']);
    await tester.pumpWidget(
      MaterialApp(home: LibraryWorkbench(controller: controller)),
    );
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).controller!.text, body);
  }

  testWidgets('按作品与章读取，刷新复用当前版，历史只在展开时显示全文', (tester) async {
    await mount(tester);
    await controller.load();
    await tester.pumpAndSettle();
    expect(reads.where((u) => u.path == '/v3/chapter').single.queryParameters, {
      'work': 'a',
      'chapter': 'c',
      'version': 'v1',
    });
    await tester.enterText(field, '甲的草稿');
    controller.select('b');
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).controller!.text, '另一作品');
    controller.select('a');
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).controller!.text, '甲的草稿');
    await tester.tap(find.text('历史提案'));
    await tester.pumpAndSettle();
    expect(find.text('已接受 · r0'), findsOneWidget);
    expect(find.text('已拒绝 · r0'), findsOneWidget);
    await tester.tap(find.text('记录accepted'));
    await tester.pumpAndSettle();
    expect(reads.last.path, '/v3/preview');
    expect(find.text(after), findsNothing);
    expect(find.textContaining('未拆信'), findsOneWidget);
    await tester.tap(find.text('核对全文'));
    await tester.pumpAndSettle();
    expect(find.text(after), findsOneWidget);
  });

  testWidgets('刷新确认保存中撤回，迟到超时不覆盖原草稿', (tester) async {
    await mount(tester);
    await tester.enterText(field, after);
    final owner = controller.controllerFor('a');
    final pending = owner.act('saveChapter', {'chapterId': 'c', 'body': after});
    await sent.future;
    expect(save, isNotNull);
    await tester.enterText(field, body);
    expect(await controller.load(), true);
    await tester.pump();
    delayed.complete();
    await pending;
    await tester.pumpAndSettle();
    expect(owner.pending, isNull);
    expect(owner.chapterSave('c')?.head, 'v2');
    expect(tester.widget<TextField>(field).controller!.text, body);
    expect(find.textContaining('服务端正文版本已变化'), findsNothing);
  });

  testWidgets('回执指纹不匹配时保留未确认请求，重新核对后恢复', (tester) async {
    await mount(tester);
    final owner = controller.controllerFor('a');
    delayed.complete();
    await owner.act('saveChapter', {'chapterId': 'c', 'body': after});
    corrupt = true;
    expect(await controller.load(), false);
    expect(owner.pending, isNotNull);
    corrupt = false;
    expect(await controller.load(), true);
    expect(owner.pending, isNull);
    await tester.pumpAndSettle();
  });
}
