import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:novel_workbench/src/author_dialog.dart';
import 'package:novel_workbench/src/controller.dart';
import 'package:novel_workbench/src/library_gateway.dart';

import 'support/model_settings_gateway.dart';
import 'workbench_test.dart' show FakeGateway;

void main() {
  for (final size in [const Size(390, 844), const Size(1440, 990)]) {
    testWidgets('同弹窗控制在途调查，回答时沿用本分支授权 $size', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = size;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final workspace = demoWorkspace();
      final calls = <Json>[];
      var ready = false;
      final gateway = ModelSettingsGateway(
        client: MockClient((r) async {
          if (r.method == 'POST') calls.add(jsonDecode(r.body));
          final state = calls.length == 1
              ? 'running'
              : calls.length == 2
              ? 'waiting'
              : 'answered';
          final root = calls.firstOrNull?['id'];
          final dialog = [
            if (state != 'running') {'text': '保留哪条线索？'},
            if (calls.length == 3) {'text': '已收到'},
          ];
          final raw = {
            'apiVersion': 3,
            'revision': workspace.revision,
            'work': 'w',
            'enabled': true,
            'epoch': 0,
            if (calls.isNotEmpty)
              'result': {'request': calls.last['id'], 'work': 'w'},
            'goals': [
              if (calls.isNotEmpty)
                {
                  'id': root,
                  'target': 1,
                  'control': 1,
                  'goal': calls.first['text'],
                  'state': 'active',
                  'selection': {
                    'chapter': workspace.chapters.first.id,
                    'text': '雨落',
                  },
                  'drafts': [],
                  'sessions': [
                    {
                      'id': root,
                      'state': state,
                      'target': 1,
                      'instruction': calls.first['text'],
                      'grants': calls.first['grants'],
                      'dialog': dialog,
                      'continuable': state == 'waiting',
                      'children': [
                        if (state == 'running' && ready)
                          {'question': '第一反应？', 'run': 'id/d1/1/1'},
                      ],
                      if (state != 'running')
                        'log': {
                          'attempts': [],
                          'actions': [],
                          'known': 0,
                          'unknown': 0,
                        },
                    },
                  ],
                },
            ],
          };
          return http.Response.bytes(
            utf8.encode(jsonEncode(raw)),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );
      addTearDown(gateway.close);
      final controller = WorkspaceController(FakeGateway())
        ..workspace = workspace
        ..details = WorkDetails(gateway, 'w', {}, {}, null);
      addTearDown(controller.dispose);
      await t.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (c) => TextButton(
              onPressed: () => showAuthor(
                c,
                controller,
                workspace.chapters.first,
                const TextSelection(baseOffset: 0, extentOffset: 2),
              ),
              child: const Text('打开'),
            ),
          ),
        ),
      );
      Future<void> press(String label) async {
        final f = find.text(label);
        await t.ensureVisible(f);
        await t.pumpAndSettle();
        await t.tap(f);
        await t.pumpAndSettle();
      }

      await press('打开');
      await press('主创改稿');
      await press('独立调查');
      await t.enterText(find.byType(TextField).first, '盲读');
      await press('只问主创');
      expect(calls.single['grants'], ['delegate']);
      ready = true;
      await t.pump(const Duration(milliseconds: 400));
      await t.pumpAndSettle();
      await press('停止调查 d1');
      expect(calls.last['op'], 'cancelChild');
      expect(calls.last['run'], 'id/d1/1/1');
      expect(find.text('主创 · 保留哪条线索？'), findsOneWidget);
      await t.enterText(find.byType(TextField).first, '雨声');
      await press('回答主创');
      expect(calls.last['session'], calls.first['id']);
      expect(calls.last['op'], 'wake');
      expect(calls.last['text'], '雨声');
      expect(calls.last.containsKey('grants'), false);
      expect(find.text('主创 · 已收到'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    });
  }
}
