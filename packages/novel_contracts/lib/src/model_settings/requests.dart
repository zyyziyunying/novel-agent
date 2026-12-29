part of '../model_settings.dart';

const modelSettingsPath = '/v3/model-settings';
const modelPreviewPath = '/v3/model-settings/preview';
const compatibilityVersion = 'builtin-v0.3.0';

final class SettingsRevisionConflict implements Exception {
  SettingsRevisionConflict(int revision, String version)
    : configRevision = integer(revision),
      activeVersion = identifier(version);

  factory SettingsRevisionConflict.fromJson(Object? value) {
    final j = object(value, {'code', 'configRevision', 'activeVersion'});
    choice(j['code'], {'config_revision_conflict'});
    return SettingsRevisionConflict(
      integer(j['configRevision']),
      identifier(j['activeVersion']),
    );
  }
  final int configRevision;
  final String activeVersion;
  Json toJson() => {
    'code': 'config_revision_conflict',
    'configRevision': configRevision,
    'activeVersion': activeVersion,
  };
}

final class SettingsQuery {
  SettingsQuery.fromJson(Object? value)
    : data = _freeze(objectWithOptional(value, {}, {'work', 'version'})) {
    for (final v in data.values) {
      identifier(v);
    }
  }
  final Json data;
  Json toJson() => data;
}

final class ProfileVersion {
  ProfileVersion.fromJson(Object? value)
    : data = _freeze(
        object(value, {
          'id',
          'profile',
          'name',
          'parent',
          'createdAt',
          'overrides',
        }),
      ) {
    for (final k in ['id', 'profile', 'name']) {
      identifier(data[k]);
    }
    optionalIdentifier(data['parent']);
    integer(data['createdAt']);
    overrides = ModelOverrides.fromJson(data['overrides']);
    if (id == data['parent'] ||
        (id == compatibilityVersion) !=
            (data['profile'] == compatibilityVersion) ||
        id == compatibilityVersion &&
            (data['parent'] != null || overrides.roles.isNotEmpty)) {
      throw const FormatException('方案版本或内置方案无效');
    }
  }
  final Json data;
  String get id => data['id'];
  late final ModelOverrides overrides;
  Json toJson() => data;
}

/// "save" creates a complete, immutable revision of a sparse profile.
/// "setWork" replaces the work patch, so removing a key restores inheritance.
final class SettingsChange {
  SettingsChange.fromJson(Object? value)
    : data = _freeze(
        objectWithOptional(
          value,
          {'requestId', 'expectedConfigRevision', 'action'},
          {'profile', 'name', 'parent', 'overrides', 'version', 'work'},
        ),
      ) {
    identifier(data['requestId']);
    integer(data['expectedConfigRevision']);
    final fields = switch (action) {
      'save' => {'profile', 'name', 'parent', 'overrides'},
      'activate' || 'restore' => {'version'},
      'setWork' => {'work', 'overrides'},
      'clearWork' => {'work'},
      _ => throw const FormatException('未知配置操作'),
    };
    object(data, {'requestId', 'expectedConfigRevision', 'action', ...fields});
    for (final k in fields) {
      switch (k) {
        case 'overrides':
          ModelOverrides.fromJson(data[k]);
        case 'parent':
          optionalIdentifier(data[k]);
        default:
          identifier(data[k]);
      }
    }
    if (data['profile'] == compatibilityVersion) {
      throw const FormatException('内置兼容方案只读');
    }
  }
  final Json data;
  String get action => readText(data['action']);
  Json toJson() => data;
}

/// Task kinds determine the available roles. A local impact check and a resume
/// are never configurable provider invocations.
final class SettingsPreviewRequest {
  SettingsPreviewRequest.fromJson(Object? value)
    : data = _freeze(
        objectWithOptional(
          value,
          {'kind'},
          {'work', 'reviews', 'temporary', 'workspaceDraft', 'workDraft'},
        ),
      ) {
    if (data.containsKey('work')) identifier(data['work']);
    if (work == null &&
        (!{'settings', 'document'}.contains(kind) ||
            data.containsKey('workDraft'))) {
      throw const FormatException('缺少作品范围');
    }
    if (data.containsKey('reviews') &&
        !{'write', 'edit', 'review'}.contains(kind)) {
      throw const FormatException('任务不支持审查');
    }
    final reviews = data.containsKey('reviews')
        ? items(data['reviews'], (v) => choice(v, {'continuity', 'style'}))
        : <String>[];
    uniqueIds(reviews);
    if (kind == 'review' && reviews.isEmpty) {
      throw const FormatException('缺少审查角色');
    }
    roles = List.unmodifiable([
      if (kind == 'settings')
        ...ModelRole.values
      else if (kind != 'review') ...[
        if ({'write', 'edit', 'discussion'}.contains(kind)) ModelRole.selection,
        ModelRole.parse(kind),
      ],
      ...reviews.map(ModelRole.parse),
    ]);
    for (final k in ['workspaceDraft', 'workDraft', 'temporary']) {
      if (data.containsKey(k)) {
        final overrides = ModelOverrides.fromJson(data[k]);
        if (k == 'temporary' &&
            !roles.toSet().containsAll(overrides.roles.keys)) {
          throw const FormatException('本次设置含无关角色');
        }
      }
    }
  }
  final Json data;
  String get kind => readText(data['kind']);
  String get digest {
    final canonical = {...data};
    if (canonical['reviews']?.isEmpty == true) canonical.remove('reviews');
    return sha256
        .convert(utf8.encode(jsonEncode(sortedJson(canonical))))
        .toString();
  }

  String? get work => data['work'];
  late final List<ModelRole> roles;
  Json toJson() => data;
}

/// Optional v3 generation extension. Absence is not encoded as an empty
/// object in older commands. Request IDs remain in the enclosing request.
final class GenerationSettings {
  GenerationSettings.fromJson(Object? value)
    : data = _freeze(
        objectWithOptional(
          value,
          {'configRevision', 'version', 'previewDigest'},
          {'temporary'},
        ),
      ) {
    integer(data['configRevision']);
    identifier(data['version']);
    _digestText(data['previewDigest']);
    if (data.containsKey('temporary')) {
      ModelOverrides.fromJson(data['temporary']);
    }
  }
  final Json data;
  Json toJson() => data;
}
