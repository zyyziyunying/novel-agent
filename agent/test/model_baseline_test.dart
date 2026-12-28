import 'dart:convert';
import 'dart:io';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import 'support/model_baseline.dart';

void main() {
  const path = 'tool/model_settings/baseline/v0.3.0.json';
  final file = File(path).existsSync() ? File(path) : File('../$path');
  final baseline = jsonDecode(file.readAsStringSync()) as Json;
  final expected = baseline['roles'] as Json;
  final request = SettingsPreviewRequest.fromJson({'kind': 'settings'});

  test('固定的 12 个旧版 Genkit 请求、模板、输入与注入 schema 逐项核对', () async {
    final captured = await captureBaseline();
    expect(expected, hasLength(12));
    expect(captured.keys, unorderedEquals(expected.keys));
    for (final role in captured.keys) {
      final row = expected[role];
      expect(captured[role], {
        'options': {
          'model': row['parameters']['model'],
          'max_tokens': row['parameters']['maxOutputTokens'],
          'response_format': {'type': 'json_object'},
          'thinking': {'type': 'disabled'},
        },
        'messagesSha256': row['messagesSha256'],
      }, reason: role);
    }
  });

  test('不带配置的 v2 和 v3 请求沿用 0.3.0 规范化指纹', () {
    final cmd = LibraryCommand.fromJson(baseline['command']);
    expect(cmd.fingerprint, baseline['fingerprint']);
    expect(
      LibraryCommand.fromV3(cmd.toV3()).fingerprint,
      baseline['fingerprint'],
    );
    expect(cmd.toJson(), baseline['command']);
    final q = WorkflowRequest.fromJson({
      'id': 'old',
      'work': 'a',
      'revision': 0,
      'kind': 'memory',
      'options': <String, dynamic>{},
    });
    expect(
      q.canonical,
      '{"id":"old","kind":"memory","options":{},"revision":0,"work":"a"}',
    );
    expect(q.steps, ['memory', 'impact']);
  });

  for (final model in ['deepseek-flash', 'existing-alias']) {
    test('兼容基线 $model 逐字段保留计量、超时、显式关闭与省略采样', () {
      final settings = model == 'deepseek-flash'
          ? ModelSettings()
          : ModelSettings(serviceModel: model);
      final preview = settings.preview(request);
      expect(preview.valid, isTrue);
      expect(
        preview.roles.map((v) => v.role.name),
        unorderedEquals(expected.keys),
      );
      for (final snapshot in preview.roles) {
        final row = expected[snapshot.role.name] as Json;
        expect(snapshot.parameters.values, {
          ...row['parameters'] as Json,
          'model': model,
        });
        for (final k in ['operationTimeoutMs', 'meter']) {
          expect(snapshot.data[k], row[k]);
        }
        expect(snapshot.data['sources'], {
          for (final k in modelFields) k: 'baseline',
        });
        expect(snapshot.data['samplingPolicy'], {
          'temperature': 'omit',
          'topP': 'omit',
        });
        expect(snapshot.data['disabled'], isEmpty);
      }
    });
  }
}
