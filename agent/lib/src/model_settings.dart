import 'package:novel_contracts/novel_contracts.dart';

part 'model_settings_resolver.dart';

/// Settings have no reference to a model client, repository or business revision.
/// Each edit returns a new value. The caller owns activation and persistence.
final class ModelSettings {
  /// Use the same alias and mode precedence as novel_agent.dart. Neither
  /// the environment nor the credential is retained by the settings value.
  factory ModelSettings.fromEnvironment(
    Map<String, String> environment, {
    bool fixture = false,
    Iterable<ModelCapability>? capabilities,
  }) => ModelSettings(
    serviceModel: environment['DEEPSEEK_MODEL'] ?? 'deepseek-flash',
    mode: fixture
        ? 'fixture'
        : (environment['DEEPSEEK_API_KEY'] ?? '').trim().isEmpty
        ? 'offline'
        : 'configured',
    capabilities: capabilities,
  );

  factory ModelSettings({
    String serviceModel = 'deepseek-flash',
    String mode = 'offline',
    Iterable<ModelCapability>? capabilities,
    int maxOutputTokens = 8192,
    int maxTimeoutMs = 90000,
  }) {
    if (!{'offline', 'fixture', 'configured'}.contains(mode)) {
      throw const FormatException('未知服务模式');
    }
    final builtIn = ProfileVersion.fromJson({
      'id': compatibilityVersion,
      'profile': compatibilityVersion,
      'name': '0.3.0 兼容方案',
      'parent': null,
      'createdAt': 0,
      'overrides': ModelOverrides.empty.toJson(),
    });
    final available = <(String, String, String), ModelCapability>{};
    for (final cap in capabilities ?? [_baselineCapability(serviceModel)]) {
      if (available.containsKey(cap.key)) throw const FormatException('重复模型能力');
      available[cap.key] = cap;
    }
    return ModelSettings._(
      _Policy(
        serviceModel,
        mode,
        Map.unmodifiable(available),
        integer(maxOutputTokens, minimum: 1),
        integer(maxTimeoutMs, minimum: 1),
      ),
      0,
      builtIn,
      Map.unmodifiable({builtIn.id: builtIn}),
      const {},
    );
  }

  // Restore immutable versions without replaying edits against today's capabilities.
  ModelSettings restore({
    required int revision,
    required String activeId,
    required Iterable<ProfileVersion> history,
    required Map<String, ModelOverrides> overrides,
    ModelOverrides? defaults,
  }) {
    final all = {...versions, for (final v in history) v.id: v};
    final selected =
        all[activeId] ?? (throw const FormatException('启用的方案版本不存在'));
    return ModelSettings._(
      _policy,
      revision,
      selected,
      Map.unmodifiable(all),
      Map.unmodifiable(overrides),
      defaults,
    );
  }

  ModelSettings._(
    this._policy,
    this.revision,
    this.active,
    this.versions,
    this.works, [
    this._defaults,
  ]);
  final ModelOverrides? _defaults;
  final _Policy _policy;
  final int revision;
  final ProfileVersion active;
  final Map<String, ProfileVersion> versions;
  final Map<String, ModelOverrides> works;

  ProfileVersion _version(String id) =>
      versions[id] ?? (throw const FormatException('方案版本不存在'));

  SettingsCatalog read(SettingsQuery query) {
    final work = query.data['work'];
    final selected = query.data['version'] == null
        ? active
        : _version(query.data['version']);
    return SettingsCatalog.fromJson({
      'configRevision': revision,
      'activeVersion': active.id,
      'versions': [
        for (final v in versions.values) {...v.data}..remove('overrides'),
      ],
      'selected': selected.toJson(),
      'work': work,
      'workOverrides': (works[work] ?? ModelOverrides.empty).toJson(),
      'capabilities': [for (final c in _policy.capabilities.values) c.toJson()],
      'mode': _policy.mode,
    });
  }

  /// The host supplies the timestamp (UTC milliseconds) and new immutable ID.
  /// A failed validation never publishes a partially edited state.
  ModelSettings apply(
    SettingsChange change, {
    String? versionId,
    int? createdAt,
  }) {
    final j = change.data;
    if (j['expectedConfigRevision'] != revision) {
      throw SettingsRevisionConflict(revision, active.id);
    }
    var next = active;
    final history = {...versions};
    final overrides = {...works};
    switch (change.action) {
      case 'save':
        if (j['parent'] != null) _version(j['parent']);
        if (versions.containsKey(versionId)) {
          throw const FormatException('方案版本已存在');
        }
        final version = ProfileVersion.fromJson({
          'id': versionId,
          'createdAt': createdAt,
          for (final k in ['profile', 'name', 'parent', 'overrides']) k: j[k],
        });
        _check(
          preview(
            SettingsPreviewRequest.fromJson({
              'kind': 'settings',
              'workspaceDraft': version.overrides.toJson(),
            }),
          ),
        );
        history[version.id] = version;
      case 'activate' || 'restore':
        next = _version(j['version']);
      case 'setWork':
        overrides[j['work']] = ModelOverrides.fromJson(j['overrides']);
      case 'clearWork':
        overrides.remove(j['work']);
    }
    final result = ModelSettings._(
      _policy,
      revision + 1,
      next,
      Map.unmodifiable(history),
      Map.unmodifiable(overrides),
      _defaults,
    );
    if (change.action == 'activate' || change.action == 'restore') {
      result._check(
        result.preview(SettingsPreviewRequest.fromJson({'kind': 'settings'})),
      );
      for (final work in overrides.keys) {
        result._checkWork(work);
      }
    } else if (j.containsKey('work')) {
      result._checkWork(j['work']);
    }
    return result;
  }

  void _checkWork(String work) => _check(
    preview(
      SettingsPreviewRequest.fromJson({'kind': 'settings', 'work': work}),
    ),
  );

  void _check(SettingsPreview preview) {
    if (!preview.valid) throw SettingsValidationFailure(preview);
  }

  SettingsPreview preview(SettingsPreviewRequest request) {
    final layers = <SettingLayer, ModelOverrides>{
      SettingLayer.workspace: request.data.containsKey('workspaceDraft')
          ? ModelOverrides.fromJson(request.data['workspaceDraft'])
          : active.id == compatibilityVersion && _defaults != null
          ? _defaults
          : active.overrides,
      if (request.work != null)
        SettingLayer.work: request.data.containsKey('workDraft')
            ? ModelOverrides.fromJson(request.data['workDraft'])
            : works[request.work] ?? ModelOverrides.empty,
      if (request.data.containsKey('temporary'))
        SettingLayer.task: ModelOverrides.fromJson(request.data['temporary']),
    };
    final conflicts = <Json>[];
    final roles = <Json>[];
    for (final role in request.roles) {
      final resolved = _resolve(_policy, role, layers, conflicts);
      if (resolved != null) roles.add(resolved);
    }
    return SettingsPreview.fromJson({
      'configRevision': revision,
      'version': active.id,
      'work': request.work,
      'kind': request.kind,
      'roles': roles,
      'conflicts': conflicts,
      'requestDigest': request.digest,
    });
  }
}

final class SettingsValidationFailure implements Exception {
  const SettingsValidationFailure(this.preview);
  final SettingsPreview preview;
}
