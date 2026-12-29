import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:novel_workbench/src/model_preview_dialog.dart';
import 'package:novel_workbench/src/model_settings_dialog.dart';

import 'support/model_settings_gateway.dart';

void main() {
  late ModelSettingsGateway gateway;
  late String work;
  GenerationSettings? applied;
  setUp(() {
    gateway = ModelSettingsGateway();
    work = 'A';
    applied = null;
  });
  tearDown(() => gateway.close());

  Future<void> tap(WidgetTester t, Finder target) async {
    await t.ensureVisible(target);
    await t.pumpAndSettle();
    await t.tap(target);
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
  }

  Future<void> click(WidgetTester t, String text) =>
      tap(t, find.text(text).last);
  Future<void> start(WidgetTester t, double width) async {
    await t.binding.setSurfaceSize(Size(width, 844));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Column(
              children: [
                TextButton(
                  onPressed: () => showModelSettings(
                    context,
                    gateway,
                    work: work,
                    title: '渡口来信 $work',
                  ),
                  child: const Text('设置'),
                ),
                TextButton(
                  onPressed: () async {
                    applied = await showModelPreview(
                      context,
                      gateway,
                      kind: 'discussion',
                      work: work,
                    );
                  },
                  child: const Text('讨论预览'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  testWidgets('参考价格只估已知输出，含可能的选材，不把上限当作总费用', (t) async {
    gateway.mode = 'configured';
    gateway.patches['A'] = {
      'roles': {
        'discussion': {'provider': 'deepseek', 'model': 'deepseek-v4-pro'},
        'selection': {'provider': 'deepseek', 'model': 'deepseek-flash'},
      },
    };
    await start(t, 390);
    await click(t, '讨论预览');
    expect(find.textContaining('0–0.143360 元'), findsOneWidget);
    expect(find.textContaining(referencePriceVersion), findsOneWidget);
    expect(find.textContaining('总费用未知'), findsOneWidget);
    expect(gateway.commands, isEmpty);
  });

  for (final width in [390.0, 1280.0]) {
    testWidgets('$width 复制工作区方案、修改角色、明确启用、恢复与版本对比', (t) async {
      await start(t, width);
      await click(t, '设置');
      expect(find.text('演示模式'), findsOneWidget);
      await click(t, '复制方案');
      await click(t, '高');
      await click(t, '版本对比');
      expect(find.textContaining('继承 → 高'), findsOneWidget);
      await click(t, '关闭对比');
      await click(t, '保存新版本');
      expect(gateway.active, compatibilityVersion);
      expect(gateway.commands.single['overrides']['roles'], {
        'plan': {'thinking': 'high'},
      });
      await click(t, '启用此版本');
      await click(t, '启用此版本');
      expect(gateway.active, 'v1');
      await tap(t, find.textContaining('初始 副本 · v1').first);
      await tap(t, find.textContaining('初始 · builtin').last);
      await click(t, '恢复此版本');
      await click(t, '恢复此版本');
      expect(gateway.active, compatibilityVersion);
      expect(gateway.commands.map((j) => j['action']), [
        'save',
        'activate',
        'restore',
      ]);
    });

    testWidgets('$width 本次讨论深入推演，下一轮不沿用，无保存请求', (t) async {
      await start(t, width);
      await click(t, '讨论预览');
      expect(find.textContaining('按需选材'), findsOneWidget);
      await click(t, '本轮深入推演 · 高');
      expect(find.textContaining('思考与最终回复共用'), findsOneWidget);
      await click(t, '使用本次设置');
      expect(applied!.data['temporary']['roles'], {
        'discussion': {'thinking': 'high'},
      });
      await click(t, '讨论预览');
      await click(t, '使用本次设置');
      expect(applied!.data.containsKey('temporary'), isFalse);
      expect(gateway.commands, isEmpty);
    });
  }

  testWidgets('单次深入开启后可显式另存，启用指针不变并使用刷新后的配置修订', (t) async {
    await start(t, 390);
    await click(t, '讨论预览');
    await click(t, '本轮深入推演 · 高');
    await click(t, '另存为方案');
    await click(t, '确认另存');
    expect(gateway.active, compatibilityVersion);
    final saved = gateway.commands.single['overrides']['roles'];
    expect(saved.keys, ['discussion']);
    expect(saved['discussion']['thinking'], 'high');
    await click(t, '使用本次设置');
    expect(applied!.data['configRevision'], 1);
    expect(
      applied!.data['temporary']['roles']['discussion']['thinking'],
      'high',
    );
  });

  testWidgets('确认时配置变化会阻止绑定，刷新列出差异并保留临时选择', (t) async {
    await start(t, 390);
    await click(t, '讨论预览');
    await click(t, '本轮深入推演 · 高');
    gateway.revision++;
    gateway.patches['A'] = {
      'roles': {
        'selection': {'thinking': 'low'},
      },
    };
    await click(t, '使用本次设置');
    expect(applied, isNull);
    await click(t, '刷新预览');
    expect(find.textContaining('关闭 → 低'), findsOneWidget);
    await click(t, '使用本次设置');
    expect(applied!.data['configRevision'], 1);
    expect(
      applied!.data['temporary']['roles']['discussion']['thinking'],
      'high',
    );
    expect(gateway.commands, isEmpty);
  });

  testWidgets('只调整规划模型，不同时覆盖继承的思考档位', (t) async {
    await start(t, 390);
    await click(t, '设置');
    await click(t, '本作品覆盖');
    await click(t, '继承模型');
    await click(t, 'pro');
    expect(find.textContaining('生效  pro · 本作品'), findsOneWidget);
    await click(t, '保存作品覆盖');
    expect(gateway.patches['A']!['roles'], {
      'plan': {'provider': 'fixture', 'model': 'pro'},
    });
  });

  testWidgets('A 的规划覆盖不会带到 B，清除后恢复继承，工作区仍是原版本', (t) async {
    await start(t, 390);
    await click(t, '设置');
    await click(t, '本作品覆盖');
    await click(t, '高');
    await click(t, '保存作品覆盖');
    expect(gateway.patches['A']!['roles'], {
      'plan': {'thinking': 'high'},
    });
    await tap(t, find.byTooltip('关闭'));
    work = 'B';
    await click(t, '设置');
    await click(t, '本作品覆盖');
    expect(find.textContaining('关闭 · 兼容默认'), findsOneWidget);
    await tap(t, find.byTooltip('关闭'));
    work = 'A';
    await click(t, '设置');
    await click(t, '本作品覆盖');
    expect(find.textContaining('高 · 本作品'), findsOneWidget);
    await click(t, '清除作品覆盖');
    await click(t, '清除覆盖');
    expect(gateway.patches, isEmpty);
    expect(gateway.active, compatibilityVersion);
  });

  testWidgets('另一页保存后核对冲突差异，合并未编辑的字段，离线也能管理', (t) async {
    gateway.mode = 'offline';
    await start(t, 1280);
    await click(t, '设置');
    expect(find.text('离线模式'), findsOneWidget);
    await click(t, '本作品覆盖');
    await click(t, '高');
    gateway.revision++;
    gateway.patches['A'] = {
      'roles': {
        'discussion': {'thinking': 'low'},
      },
    };
    await click(t, '保存作品覆盖');
    expect(gateway.commands, isEmpty);
    await click(t, '核对差异');
    expect(find.textContaining('低 → 继承'), findsOneWidget);
    await click(t, '保留草稿并刷新');
    await click(t, '保存作品覆盖');
    expect(gateway.patches['A']!['roles'], {
      'plan': {'thinking': 'high'},
      'discussion': {'thinking': 'low'},
    });
  });

  testWidgets('断连重开保留修改，迟到预览不覆盖新选择', (t) async {
    await start(t, 1280);
    await click(t, '设置');
    gateway.offline = true;
    await click(t, '高');
    expect(find.text('服务已断开。'), findsOneWidget);
    await tap(t, find.byTooltip('关闭'));
    final before = gateway;
    gateway = ModelSettingsGateway()..resume(before);
    before.close();
    await click(t, '设置');
    expect(find.textContaining('高 · 工作区'), findsOneWidget);
    final blocker = gateway.pending['low'] = Completer<void>();
    await t.tap(find.text('低'));
    await t.pump();
    await click(t, '最高');
    blocker.complete();
    await t.pumpAndSettle();
    expect(find.textContaining('最高 · 工作区'), findsOneWidget);
    await click(t, '保存新版本');
    expect(
      gateway.commands.single['overrides']['roles']['plan']['thinking'],
      'max',
    );
  });

  testWidgets('参数越界与同层冲突不能保存，明确清空采样字段后通过', (t) async {
    await start(t, 390);
    await click(t, '设置');
    await click(t, '高级参数');
    final temp = find.byKey(const ValueKey('plan-temperature-false'));
    await t.ensureVisible(temp);
    await t.enterText(temp, '3');
    await t.pumpAndSettle();
    expect(find.textContaining('允许范围'), findsWidgets);
    await t.enterText(temp, '0.8');
    await t.pumpAndSettle();
    await click(t, '高');
    expect(find.textContaining('温度与思考模式冲突'), findsWidgets);
    expect(
      t
          .widget<FilledButton>(find.widgetWithText(FilledButton, '保存新版本'))
          .onPressed,
      isNull,
    );
    await tap(t, find.text('明确不发送').first);
    await click(t, '保存新版本');
    expect(gateway.commands.single['overrides']['roles']['plan'], {
      'thinking': 'high',
      'temperature': null,
    });
  });
}
