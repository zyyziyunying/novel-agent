import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:novel_workbench/src/library_gateway.dart';
import 'package:novel_workbench/src/model_history_dialog.dart';

Json _record(
  String id, {
  bool withInputs = false,
  bool demo = false,
  bool reuse = false,
  bool inconsistent = false,
}) {
  final kind = demo ? 'memory' : 'style';
  final role = ModelRole.parse(kind);
  final p = ModelParameters.fromJson(role, {
    'provider': 'deepseek',
    'model': 'deepseek-flash',
    'thinking': 'low',
    'maxOutputTokens': 504,
    'inputLimitUnits': 16000,
    'timeoutMs': 23000,
  });
  final request = SettingsPreviewRequest.fromJson({
    'kind': demo ? 'memory' : 'review',
    'work': 'w',
    if (!demo) 'reviews': ['style'],
  });
  Json attempt(int seq) => {
    'binding': id,
    'seq': seq,
    'role': kind,
    'started': 1000,
    'target': demo ? 'chapter-2' : 'style',
    'attempt': seq,
    'units': 1100,
    'status': seq == 1 && !demo ? 'failed' : 'completed',
    if (seq == 1 && !demo) 'reason': 'http_429',
    'input': 'snapshot-$seq',
    'wire': 'wire-$seq',
    if (withInputs) ...{
      'data': {'body': '作者正文 · 第 $seq 次'},
      'messages': [
        {'role': 'user', 'content': '第 $seq 次发送的原文'},
      ],
    },
    if (!demo)
      'usage': {
        if (seq == 2) ...{
          'inputTokens': 30,
          'outputTokens': 17,
          'cachedInputTokens': 5,
          'uncachedInputTokens': 25,
          'reasoningTokens': 7,
          'estimatedCost': 0.0001862,
          'currency': 'CNY',
          'priceVersion': 'deepseek-peak-2026-12-28',
        },
        'attempt': {
          'parameterDigest': p.digest,
          'sent': true,
          'elapsedMs': 157,
          'queueMs': 40,
          'httpStatus': seq == 1 ? 429 : 200,
          'responseModel': 'deepseek-flash',
          'request': {
            'model': p.values['model'],
            'max_tokens': inconsistent ? 800 : 504,
            'thinking': {'type': 'enabled'},
            'reasoning_effort': 'low',
            'extraMetadata': '不应显示的请求元数据',
          },
        },
      },
  };
  return {
    'id': id,
    'kind': request.kind,
    'work': 'w',
    'request': {'id': '任务 A', 'instruction': '隐藏要求'},
    'created': 1000,
    'rollingAlias': !demo,
    'template': 'v1',
    'provider': demo ? 'fixture/local' : 'deepseek/deepseek-flash',
    'preview': {
      'work': 'w',
      'configRevision': 7,
      'version': compatibilityVersion,
      'requestDigest': request.digest,
      'kind': request.kind,
      'conflicts': [],
      'roles': [
        {
          'role': kind,
          'parameters': p.values,
          'parameterDigest': p.digest,
          'sources': {
            for (final k in modelFields)
              k: k == 'thinking' ? 'task' : 'baseline',
          },
          'disabled': {
            'temperature': {'requested': 0.6, 'reason': '开启思考后不可用'},
          },
          'samplingPolicy': {'temperature': 'omit', 'topP': 'omit'},
          'capabilityVersion': 's2',
          'operationTimeoutMs': null,
          'meter': demo ? 'chapterJson' : 'systemAndPrompt',
        },
      ],
    },
    'attempts': [if (!reuse) attempt(1), if (!demo) attempt(2)],
    'skips': [
      if (reuse)
        {
          'role': 'memory',
          'reason': 'reused',
          'product': 'new',
          'origin': 'old',
        },
    ],
    'products': [],
  };
}

void main() {
  late List<Uri> queries;
  late ScopedGateway gateway;
  bool wrongInput = false;
  setUp(() {
    queries = [];
    wrongInput = false;
    gateway = ScopedGateway(
      endpoint: Uri.parse('http://localhost'),
      token: 'test',
      client: MockClient((r) async {
        queries.add(r.url);
        expect(r.method, 'GET');
        final q = r.url.queryParameters;
        expect(q['work'], 'w');
        final id = q['id'];
        final inputs = q['inputs'] == 'true';
        final body = switch (r.url.path) {
          '/v3/model-origin' => {
            'origin': {
              'binding': 'memory',
              'seq': q['product'] == 'last' ? 14 : 1,
              'origin': null,
            },
          },
          '/v3/model-binding' => {
            ..._record(id!, withInputs: inputs, demo: id == 'memory'),
            if (inputs && wrongInput) 'work': 'different',
          },
          _ => throw StateError('unexpected request'),
        };
        return http.Response.bytes(
          utf8.encode(jsonEncode({'revision': 1, 'apiVersion': 3, ...body})),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );
  });
  tearDown(() => gateway.close());

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> open(
    WidgetTester tester, {
    Json? binding,
    String? id,
    bool compact = false,
    String? product,
    double scale = 1,
  }) async {
    tester.view.physicalSize = compact
        ? const Size(390, 800)
        : const Size(1220, 960);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showModelHistory(
                context,
                gateway,
                work: 'w',
                bindingId: id,
                binding: binding,
                kind: product == null ? null : 'memory',
                product: product,
              ),
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tap(tester, find.text('打开'));
  }

  testWidgets('390 屏幕逐次核对请求与分层来源，未知用量保留，按需读取本次消息', (tester) async {
    await open(tester, id: 'a', compact: true);
    expect(queries.single.queryParameters.containsKey('inputs'), isFalse);
    expect(find.textContaining('配置修订 7'), findsOneWidget);
    expect(find.textContaining('隐藏要求'), findsNothing);
    await tap(tester, find.text('文笔审查'));
    expect(find.text('仅本次'), findsOneWidget);
    expect(find.textContaining('开启思考后不可用'), findsOneWidget);
    await tap(tester, find.text('第 1 次 · 失败'));
    expect(find.textContaining('请求受到限流'), findsOneWidget);
    expect(find.text('输入 未知 · 输出 未知 token'), findsOneWidget);
    await tap(tester, find.text('第 1 次 · 失败'));
    await tap(tester, find.text('第 2 次 · 已完成'));
    expect(find.textContaining('耗时 157 毫秒'), findsOneWidget);
    expect(find.text('输入 30 · 输出 17 token'), findsOneWidget);
    expect(find.textContaining('缓存命中 5 · 未命中 25'), findsOneWidget);
    expect(find.textContaining('思考 7 token'), findsOneWidget);
    expect(find.textContaining('0.00018620 CNY'), findsOneWidget);
    await tap(tester, find.text('发送参数与冻结预览一致'));
    expect(find.textContaining('reasoning_effort  low'), findsOneWidget);
    expect(find.textContaining('不应显示的请求元数据'), findsNothing);
    expect(queries, hasLength(1));
    await tap(tester, find.text('查看输入与发送消息'));
    expect(queries.last.queryParameters['inputs'], 'true');
    expect(find.textContaining('作者正文 · 第 2 次'), findsOneWidget);
    expect(find.textContaining('作者正文 · 第 1 次'), findsNothing);
    await tap(tester, find.text('已校验的请求消息'));
    expect(find.textContaining('第 2 次发送的原文'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  testWidgets('复用标明未调用，原记忆按当前作品追溯到对应尝试', (tester) async {
    await open(tester, binding: _record('reuse', demo: true, reuse: true));
    expect(queries, isEmpty);
    expect(find.textContaining('演示模型'), findsOneWidget);
    expect(find.textContaining('0 次尝试 · 1 次复用'), findsOneWidget);
    await tap(tester, find.text('逐章记忆'));
    await tap(tester, find.text('查看原记忆提取'));
    expect(queries.first.queryParameters, {
      'work': 'w',
      'kind': 'memory',
      'product': 'old',
    });
    expect(queries.last.queryParameters['id'], 'memory');
    expect(find.textContaining('第 2 章 · 第 1 次 · 已完成 · 此产物'), findsOneWidget);
    expect(find.textContaining('参考费用'), findsNothing);
    expect(tester.takeException(), isNull);
  });
  testWidgets('长篇补建优先定位所选章，390 像素窄屏放大字号后仍可逐批查看', (tester) async {
    final record = _record('memory', demo: true);
    final template = record['attempts'].single as Json;
    record['attempts'] = [
      for (var n = 1; n < 15; n++)
        {...template, 'seq': n, 'target': 'chapter-$n'},
    ];
    await open(
      tester,
      binding: record,
      product: 'last',
      compact: true,
      scale: 1.35,
    );
    expect(find.textContaining('第 14 章 · 第 1 次 · 已完成 · 此产物'), findsOneWidget);
    expect(find.textContaining('第 13 章 · 第 1 次'), findsNothing);
    await tap(tester, find.text('查看更多 · 还剩 4 条'));
    expect(find.textContaining('第 13 章 · 第 1 次'), findsOneWidget);
    expect(queries.single.path, '/v3/model-origin');
    expect(tester.takeException(), isNull);
  });
  testWidgets('缺少绑定时不以当前模型推测历史，也不请求设置', (tester) async {
    await open(tester);
    expect(find.textContaining('历史参数未知'), findsOneWidget);
    expect(queries, isEmpty);
  });
  testWidgets('揭示请求参数差异，拒绝不匹配的输入，刷新只读', (tester) async {
    await open(tester, binding: _record('a', inconsistent: true));
    await tap(tester, find.text('文笔审查'));
    await tap(tester, find.text('第 2 次 · 已完成'));
    await tap(tester, find.text('发送参数与冻结预览不一致'));
    expect(find.textContaining('max_tokens  800 · 预览 504'), findsOneWidget);
    wrongInput = true;
    await tap(tester, find.text('查看输入与发送消息'));
    expect(find.textContaining('无法核对本次输入'), findsOneWidget);
    expect(find.textContaining('作者正文'), findsNothing);
    await tap(tester, find.byTooltip('关闭尝试 #2 · 输入'));
    await tap(tester, find.byTooltip('刷新调用记录'));
    expect(queries.length, 2);
    expect(queries.last.queryParameters, {'work': 'w', 'id': 'a'});
    expect(tester.takeException(), isNull);
  });
}
