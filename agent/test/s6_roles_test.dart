import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import 'support/model_baseline.dart';

void main() {
  test('S6 逐键覆盖，核对目标预览与发送，其余 11 个模拟请求不变', () async {
    final baseline = await captureBaseline();
    final settings = deepSeekSettings();
    const override = {
      'provider': 'deepseek',
      'model': 'deepseek-v4-pro',
      'thinking': 'high',
      'maxOutputTokens': 1234,
    };
    for (final role in ModelRole.values) {
      final preview = settings.preview(
        SettingsPreviewRequest.fromJson({
          'kind': 'settings',
          'temporary': {
            'roles': {role.name: override},
          },
        }),
      );
      expect(preview.valid, isTrue, reason: role.name);
      final target = preview.roles.singleWhere((s) => s.role == role);
      final parameters = target.parameters.values;
      for (final field in override.entries) {
        expect(parameters[field.key], field.value, reason: role.name);
      }
      expect(await captureBaseline(preview: preview), {
        ...baseline,
        role.name: {
          ...baseline[role.name]!,
          'options': {
            'model': parameters['model'],
            'max_tokens': parameters['maxOutputTokens'],
            'thinking': {'type': 'enabled'},
            'reasoning_effort': parameters['thinking'],
            'response_format': {'type': 'json_object'},
          },
        },
      }, reason: role.name);
    }
  });
}
