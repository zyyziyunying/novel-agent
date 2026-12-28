import 'dart:convert';

import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

Json patch(Json fields) => {
  'roles': {'write': fields},
};

void main() {
  test('稀疏覆盖保留三态、深冻结与 JSON 往返', () {
    final fields = <String, dynamic>{
      'temperature': null,
      'thinking': 'high',
      'timeoutMs': 300,
    };
    final raw = patch(fields);
    final settings = ModelOverrides.fromJson(raw);
    fields['temperature'] = 2;
    final copy = ModelOverrides.fromJson(jsonDecode(jsonEncode(settings)));
    expect(copy.roles[ModelRole.write], {
      'temperature': null,
      'thinking': 'high',
      'timeoutMs': 300,
    });
    expect(copy.roles[ModelRole.write]!.containsKey('topP'), isFalse);
    expect(
      () => copy.roles[ModelRole.write]!['temperature'] = 1,
      throwsUnsupportedError,
    );
    expect(() => copy.roles.clear(), throwsUnsupportedError);
  });

  test('拒绝未知键、错误类型、越界、非有限数和供应商私有字段', () {
    for (final field in <Json>[
      {'provider': 'deepseek'},
      {'model': 'm'},
      {'model': null, 'provider': 'deepseek'},
      {'provider': 'deepseek', 'model': 'https://invalid.invalid'},
      {'temperature': '1'},
      {'temperature': -0.1},
      {'temperature': 2.01},
      {'temperature': double.nan},
      {'topP': double.infinity},
      {'topP': 0},
      {'topP': 1.01},
      {'thinking': 'auto'},
      {'thinking': true},
      {'thinking': null},
      for (final name in ['timeoutMs', 'maxOutputTokens', 'inputLimitUnits'])
        for (final bad in [null, 0, -1, 1.5, '10', false, 9007199254740992])
          {name: bad},
      {'inputLimitUnits': 32001},
      for (final k in [
        'apiKey',
        'api_key',
        'Authorization',
        'baseURL',
        'headers',
        'reasoning_content',
        'outputSchema',
        'tools',
        'instruction',
      ])
        {k: 'forbidden'},
    ]) {
      expect(
        () => ModelOverrides.fromJson(patch(field)),
        throwsFormatException,
        reason: field.keys.join(),
      );
    }
    for (final raw in <Json>[
      {
        'roles': {'impact': {}},
      },
      {
        'roles': {'unknown': {}},
      },
      {
        'roles': {'plan': null},
      },
      {
        'roles': {
          'memory': {'inputLimitUnits': 24001},
        },
      },
      {
        'roles': {
          'summary': {'inputLimitUnits': 16001},
        },
      },
      {'roles': {}, 'apiKey': 'x'},
      {'roles': []},
    ]) {
      expect(() => ModelOverrides.fromJson(raw), throwsFormatException);
    }
  });

  test('预览任务只接受相关职责，讨论和改稿各自带一次选材', () {
    for (final entry in <String, List<String>>{
      'edit': ['selection', 'edit'],
      'write': ['selection', 'write'],
      'discussion': ['selection', 'discussion'],
      'memory': ['memory'],
      'impactAdvice': ['impactAdvice'],
      'summary': ['summary'],
      'document': ['document'],
      'blurb': ['blurb'],
      'plan': ['plan'],
      'review': ['continuity', 'style'],
    }.entries) {
      final r = SettingsPreviewRequest.fromJson({
        'kind': entry.key,
        'work': 'A',
        if (entry.key == 'review') 'reviews': entry.value,
      });
      expect(r.roles.map((v) => v.name), entry.value);
    }
    for (final raw in <Json>[
      {'kind': 'write'},
      {'kind': 'resume', 'work': 'A'},
      {'kind': 'impact', 'work': 'A'},
      {'kind': 'review', 'work': 'A'},
      {
        'kind': 'review',
        'work': 'A',
        'reviews': ['style', 'style'],
      },
      {'kind': 'document', 'workDraft': patch({})},
      {
        'kind': 'memory',
        'work': 'A',
        'temporary': patch({'temperature': 1}),
      },
      {
        'kind': 'discussion',
        'work': 'A',
        'reviews': ['style'],
      },
      {'kind': 'settings', 'temporary': null},
    ]) {
      expect(() => SettingsPreviewRequest.fromJson(raw), throwsFormatException);
    }
  });

  test('历史调用允许缺测，不补零，不允许推理原文、凭证或无依据金额', () {
    expect(ModelCallRecord.fromJson(<String, dynamic>{}).toJson(), isEmpty);
    final raw = {
      'usage': {
        'inputTokens': 42,
        'outputTokens': 30,
        'reasoningTokens': null,
        'cachedInputTokens': 12,
        'estimatedCost': 0.01,
        'currency': 'CNY',
        'priceVersion': 'fixture',
      },
      'bindingId': 'b1',
      'finishReason': 'stop',
      'responseModel': 'alias',
      'elapsedMs': 5,
    };
    expect(jsonDecode(jsonEncode(ModelCallRecord.fromJson(raw))), raw);
    for (final bad in <Json>[
      {'reasoning_content': 'private'},
      {'api_key': 'x'},
      {
        'usage': {'reasoning_content': 'private'},
      },
      {
        'usage': {'cost': 1},
      },
      {
        'usage': {'estimatedCost': 1, 'currency': 'CNY'},
      },
      {
        'usage': {'outputTokens': -1},
      },
      {
        'usage': {'cost': double.nan, 'currency': 'CNY'},
      },
      {'elapsedMs': -1},
      {'snapshot': {}},
    ]) {
      expect(() => ModelCallRecord.fromJson(bad), throwsFormatException);
    }
  });

  test('配置写入按操作限制字段，内置方案只读', () {
    final common = {'requestId': 'a', 'expectedConfigRevision': 0};
    for (final fields in <Json>[
      {
        'action': 'save',
        'profile': compatibilityVersion,
        'name': 'x',
        'parent': null,
        'overrides': patch({}),
      },
      {'action': 'activate', 'version': 'v1', 'work': 'A'},
      {'action': 'clearWork', 'work': 'A', 'overrides': patch({})},
      {'action': 'setWork', 'work': 'A', 'overrides': null},
      {'action': 'restore', 'version': 'v1', 'expectedConfigRevision': -1},
      {'action': 'unknown'},
    ]) {
      expect(
        () => SettingsChange.fromJson({...common, ...fields}),
        throwsFormatException,
      );
    }
    expect(() => SettingsQuery.fromJson({'work': null}), throwsFormatException);
    expect(modelSettingsPath, '/v3/model-settings');
    expect(modelPreviewPath, '/v3/model-settings/preview');
  });
}
