part of '../model_settings.dart';

String _digestText(Object? value) {
  final text = identifier(value);
  if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(text)) {
    throw const FormatException('参数摘要格式无效');
  }
  return text;
}

final _layerNames = SettingLayer.values.map((l) => l.name).toSet();

/// One frozen role. Unsent fields retain their origin and, when disabled,
/// their requested value and reason for the preview.
final class RoleSnapshot {
  RoleSnapshot.fromJson(Object? value)
    : data = _freeze(
        object(value, {
          'role',
          'parameters',
          'parameterDigest',
          'sources',
          'disabled',
          'capabilityVersion',
          'operationTimeoutMs',
          'meter',
          'samplingPolicy',
        }),
      ) {
    if (_digestText(data['parameterDigest']) != parameters.digest) {
      throw const FormatException('生效参数与摘要不符');
    }
    identifier(data['capabilityVersion']);
    if (data['operationTimeoutMs'] != null) {
      integer(data['operationTimeoutMs'], minimum: 1);
    }
    choice(data['meter'], {'chapterJson', 'systemAndPrompt'});
    final sources = object(data['sources'], modelFields);
    for (final v in sources.values) {
      choice(v, _layerNames);
    }
    if (sources['provider'] != sources['model']) {
      throw const FormatException('模型来源不一致');
    }
    final disabled = objectWithOptional(data['disabled'], {}, _sampling);
    final policy = object(data['samplingPolicy'], _sampling);
    for (final k in _sampling) {
      if (disabled.containsKey(k)) {
        final info = object(disabled[k], {'requested', 'reason'});
        _sample(k, info['requested']);
        readText(info['reason']);
        if (parameters.values.containsKey(k)) {
          throw const FormatException('停用项不能发送');
        }
      }
      if (policy[k] != (parameters.values.containsKey(k) ? 'send' : 'omit')) {
        throw const FormatException('采样发送策略不匹配');
      }
    }
  }
  final Json data;
  late final ModelRole role = ModelRole.parse(data['role']);
  late final ModelParameters parameters = ModelParameters.fromJson(
    role,
    data['parameters'],
  );
  String? get outputWarning => parameters.values['thinking'] == 'off'
      ? null
      : '思考与最终回复共用 ${parameters.values['maxOutputTokens']} 个输出 token，回复可能被截断。';
  Json toJson() => data;
}

final class SettingsConflict {
  SettingsConflict.fromJson(Object? value)
    : data = _freeze(
        object(value, {'role', 'layer', 'field', 'code', 'message'}),
      ) {
    ModelRole.parse(data['role']);
    choice(data['layer'], _layerNames);
    choice(data['field'], modelFields);
    identifier(data['code']);
    readText(data['message']);
  }
  final Json data;
  Json toJson() => data;
}

final class SettingsPreview {
  SettingsPreview.fromJson(Object? value)
    : data = _freeze(
        object(value, {
          'configRevision',
          'version',
          'work',
          'kind',
          'roles',
          'conflicts',
          'requestDigest',
        }),
      ) {
    integer(data['configRevision']);
    identifier(data['version']);
    _digestText(data['requestDigest']);
    optionalIdentifier(data['work']);
    choice(data['kind'], {'settings', 'review', ...ModelRole.names});
    final ids = roles.map((r) => r.role.name).toSet();
    if (ids.length != roles.length ||
        conflicts.any((c) => ids.contains(c.data['role'])) ||
        roles.isEmpty && conflicts.isEmpty) {
      throw const FormatException('预览角色重复或缺失');
    }
    final covered = {
      ...ids,
      for (final c in conflicts) c.data['role'] as String,
    };
    final expected = SettingsPreviewRequest.fromJson({
      'kind': data['kind'],
      'work': ?data['work'],
      if (const {'write', 'edit', 'review'}.contains(data['kind']))
        'reviews': covered.intersection({'continuity', 'style'}).toList(),
    }).roles.map((r) => r.name).toSet();
    if (covered.length != expected.length || !covered.containsAll(expected)) {
      throw const FormatException('预览角色与任务不符');
    }
  }
  final Json data;
  late final List<RoleSnapshot> roles = items(
    data['roles'],
    RoleSnapshot.fromJson,
  );
  late final List<SettingsConflict> conflicts = items(
    data['conflicts'],
    SettingsConflict.fromJson,
  );
  bool get valid => conflicts.isEmpty;
  // Covers work, task, versions and origins, unlike a parameter digest.
  String get previewDigest =>
      sha256.convert(utf8.encode(jsonEncode(sortedJson(data)))).toString();
  GenerationSettings bind(SettingsPreviewRequest request) {
    if (!valid ||
        request.digest != data['requestDigest'] ||
        request.work != data['work'] ||
        request.kind != data['kind'] ||
        request.kind == 'settings' ||
        request.data.containsKey('workDraft') ||
        request.data.containsKey('workspaceDraft') ||
        request.roles.length != roles.length ||
        !request.roles.toSet().containsAll(roles.map((r) => r.role))) {
      throw const FormatException('请先为正式任务重新预览');
    }
    return GenerationSettings.fromJson({
      'configRevision': data['configRevision'],
      'version': data['version'],
      'previewDigest': previewDigest,
      if (request.data.containsKey('temporary'))
        'temporary': request.data['temporary'],
    });
  }

  Json toJson() => data;
}

/// Read/write result payload, inside the existing v3 envelope. Only the
/// requested work and selected revision carry full overrides.
final class SettingsCatalog {
  SettingsCatalog.fromJson(Object? value)
    : data = _freeze(
        object(value, {
          'configRevision',
          'activeVersion',
          'versions',
          'selected',
          'work',
          'workOverrides',
          'capabilities',
          'mode',
        }),
      ) {
    integer(data['configRevision']);
    final ids = items(data['versions'], (v) {
      final j = object(v, {'id', 'profile', 'name', 'parent', 'createdAt'});
      identifier(j['profile']);
      identifier(j['name']);
      integer(j['createdAt']);
      optionalIdentifier(j['parent']);
      return identifier(j['id']);
    });
    uniqueIds(ids);
    if (!ids.contains(identifier(data['activeVersion'])) ||
        !ids.contains(selected.id)) {
      throw const FormatException('缺少方案版本');
    }
    optionalIdentifier(data['work']);
    if (workOverrides.roles.isNotEmpty && data['work'] == null) {
      throw const FormatException('工作区不能带作品覆盖');
    }
    choice(data['mode'], {'offline', 'fixture', 'configured'});
    if (capabilities.map((c) => c.key).toSet().length != capabilities.length) {
      throw const FormatException('重复能力');
    }
  }
  final Json data;
  late final ProfileVersion selected = ProfileVersion.fromJson(
    data['selected'],
  );
  late final ModelOverrides workOverrides = ModelOverrides.fromJson(
    data['workOverrides'],
  );
  late final List<ModelCapability> capabilities = items(
    data['capabilities'],
    ModelCapability.fromJson,
  );
  Json toJson() => data;
}

/// A missing counter is unknown. Some providers include reasoning in output
/// and cache hits in input. Do not add them again.
final class ModelUsage {
  ModelUsage.fromJson(Object? value)
    : data = _freeze(
        objectWithOptional(value, {}, {
          'inputTokens',
          'outputTokens',
          'reasoningTokens',
          'cachedInputTokens',
          'uncachedInputTokens',
          'totalTokens',
          'cost',
          'estimatedCost',
          'currency',
          'priceVersion',
        }),
      ) {
    for (final e in data.entries) {
      if (e.value == null) continue;
      switch (e.key) {
        case 'currency' || 'priceVersion':
          identifier(e.value);
        case 'cost' || 'estimatedCost':
          if (e.value is! num ||
              e.value < 0 ||
              data['currency'] == null ||
              e.key == 'estimatedCost' && data['priceVersion'] == null) {
            throw const FormatException('金额或价格依据无效');
          }
        default:
          integer(e.value);
      }
    }
  }
  final Json data;
  Json toJson() => data;
}

/// Optional extension for a persisted v3 result. No synthetic defaults for
/// old tasks: missing bindings and counts remain unknown.
final class ModelCallRecord {
  ModelCallRecord.fromJson(Object? value)
    : data = _freeze(
        objectWithOptional(value, {}, {
          'bindingId',
          'snapshot',
          'usage',
          'responseModel',
          'elapsedMs',
          'finishReason',
        }),
      ) {
    for (final e in data.entries) {
      switch (e.key) {
        case 'snapshot':
          RoleSnapshot.fromJson(e.value);
        case 'usage':
          ModelUsage.fromJson(e.value);
        case 'elapsedMs':
          integer(e.value);
        default:
          identifier(e.value);
      }
    }
  }
  final Json data;
  Json toJson() => data;
}
