part of 'model_settings.dart';

final class _Policy {
  const _Policy(
    this.model,
    this.mode,
    this.capabilities,
    this.outputLimit,
    this.timeoutLimit,
  );
  final String model, mode;
  final Map<(String, String, String), ModelCapability> capabilities;
  final int outputLimit, timeoutLimit;
}

/// Only the old request shape is available by default. S2 supplies verified
/// combinations. An environment alias is never silently changed to Flash.
ModelCapability _baselineCapability(String model) => ModelCapability.fromJson({
  'provider': 'deepseek',
  'model': model,
  'thinking': 'off',
  'temperatureAllowed': false,
  'topPMin': null,
  'maxOutputTokens': 8192,
  'timeoutMs': 90000,
  'evidence': 'baseline',
  'version': compatibilityVersion,
  'interface': 'chat.completions',
  'adapter': 'genkit_openai-1.0.0',
});

Json _baseline(ModelRole role, String model) => {
  'provider': 'deepseek',
  'model': model,
  'thinking': 'off',
  'inputLimitUnits': role.inputCeiling,
  'maxOutputTokens': switch (role) {
    ModelRole.write ||
    ModelRole.edit ||
    ModelRole.memory ||
    ModelRole.discussion => 8192,
    ModelRole.summary || ModelRole.blurb || ModelRole.document => 2048,
    _ => 4096,
  },
  'timeoutMs': role == ModelRole.selection ? 20000 : 90000,
};

Json? _resolve(
  _Policy policy,
  ModelRole role,
  Map<SettingLayer, ModelOverrides> layers,
  List<Json> conflicts,
) {
  final params = _baseline(role, policy.model);
  final origins = {for (final key in modelFields) key: SettingLayer.baseline};
  final disabled = <String, dynamic>{};
  final before = conflicts.length;
  void conflict(String field, String code, String message) {
    conflicts.add({
      'role': role.name,
      'layer': origins[field]!.name,
      'field': field,
      'code': code,
      'message': message,
    });
  }

  // Merge from scratch for every preview. Disabled values are retained in the
  // sparse source, so reverting a mode does not lose the original setting.
  for (final entry in layers.entries) {
    final patch = entry.value.roles[role];
    if (patch == null) continue;
    for (final field in patch.entries) {
      origins[field.key] = entry.key;
      if (field.value == null) {
        params.remove(field.key);
      } else {
        params[field.key] = field.value;
      }
    }
    if (patch['temperature'] != null &&
        (patch['thinking'] != null && patch['thinking'] != 'off' ||
            patch['topP'] != null)) {
      conflict('temperature', 'samplingConflict', '同层不能同时设置温度与开启思考或 topP。');
      return null;
    }
  }

  final key = (
    params['provider'] as String,
    params['model'] as String,
    params['thinking'] as String,
  );
  final capability = policy.capabilities[key]?.data;
  if (capability == null) {
    if (!policy.capabilities.keys.any(
      (k) => k.$1 == key.$1 && k.$2 == key.$2,
    )) {
      conflict('model', 'unknownModel', '请选择能力表中的供应商和模型。');
    } else {
      conflict('thinking', 'unsupportedMode', '该模型未验证此思考档位，请调整模型或档位。');
    }
    return null;
  }
  if (const {'documented', 'sdk'}.contains(capability['evidence'])) {
    conflict('thinking', 'unverifiedMode', '该组合尚未通过请求验证，请选择已验证的档位。');
    return null;
  }
  void checkLimit(String field, int serviceLimit) {
    final limit = integer(capability[field]);
    final maximum = limit < serviceLimit ? limit : serviceLimit;
    if (params[field] > maximum) {
      conflict(field, 'limit', '请将 $field 调整为 1 至 $maximum。');
    }
  }

  checkLimit('maxOutputTokens', policy.outputLimit);
  checkLimit('timeoutMs', policy.timeoutLimit);

  void incompatible(String field, String reason, Iterable<String> controls) {
    if (controls.any(
      (other) => origins[other]!.index > origins[field]!.index,
    )) {
      disabled[field] = {'requested': params.remove(field), 'reason': reason};
    } else {
      conflict(field, 'unsupportedSampling', reason);
    }
  }

  if (params['temperature'] != null &&
      capability['temperatureAllowed'] != true) {
    incompatible('temperature', '当前模型和思考档位不允许发送温度，请清除温度。', [
      'model',
      'thinking',
    ]);
  }
  if (params['topP'] != null) {
    final min = capability['topPMin'];
    if (min == null || params['topP'] < min) {
      incompatible(
        'topP',
        min == null ? '当前模式不发送 topP，请清除设置。' : '当前模式要求 topP 至少为 $min。',
        ['model', 'thinking'],
      );
    }
  }
  if (params['temperature'] != null && params['topP'] != null) {
    final older = origins['temperature']!.index < origins['topP']!.index
        ? 'temperature'
        : 'topP';
    incompatible(older, '一次只能显式调整一个采样参数。', ['temperature', 'topP']);
  }
  if (conflicts.length != before) return null;

  final effective = ModelParameters.fromJson(role, params);
  return {
    'role': role.name,
    'parameters': effective.values,
    'parameterDigest': effective.digest,
    'sources': {for (final e in origins.entries) e.key: e.value.name},
    'disabled': disabled,
    'capabilityVersion': capability['version'],
    'operationTimeoutMs':
        const {
          ModelRole.write,
          ModelRole.edit,
          ModelRole.discussion,
        }.contains(role)
        ? 90000
        : null,
    'meter': role == ModelRole.memory ? 'chapterJson' : 'systemAndPrompt',
    'samplingPolicy': {
      for (final k in ['temperature', 'topP'])
        k: params.containsKey(k) ? 'send' : 'omit',
    },
  };
}
