import 'dart:async';

import 'package:novel_contracts/novel_contracts.dart';
import 'package:novel_workbench/src/gateway.dart';
import 'package:novel_workbench/src/library_gateway.dart';

class ModelSettingsGateway extends ScopedGateway {
  ModelSettingsGateway({super.client})
    : super(endpoint: Uri.parse('http://localhost:4100'), token: 'fixture');
  String active = compatibilityVersion;
  int revision = 0;
  final versions = <String, Json>{
    compatibilityVersion: {
      'id': compatibilityVersion,
      'name': '初始',
      'profile': compatibilityVersion,
      'createdAt': 0,
      'parent': null,
      'overrides': ModelOverrides.empty.toJson(),
    },
  };
  final patches = <String, Json>{};
  final commands = <Json>[];
  final pending = <String, Completer<void>>{};
  bool offline = false;
  String mode = 'fixture';

  @override
  Future<SettingsCatalog> modelSettings({String? work, String? version}) async {
    if (offline) throw const GatewayFailure('服务已断开。');
    return SettingsCatalog.fromJson({
      'work': work,
      'mode': mode,
      'activeVersion': active,
      'configRevision': revision,
      'workOverrides': patches[work] ?? ModelOverrides.empty.toJson(),
      'versions': [
        for (final v in versions.values) {...v}..remove('overrides'),
      ],
      'selected': versions[version ?? active],
      'capabilities': [
        for (final model in ['flash', 'pro'])
          for (final t in ThinkingMode.values)
            {
              'provider': 'fixture',
              'model': model,
              'thinking': t.name,
              'temperatureAllowed': t == ThinkingMode.off,
              'topPMin': null,
              'maxOutputTokens': 8192,
              'timeoutMs': 90000,
              'interface': 'fixture',
              'adapter': 'fixture',
              'version': 'v1',
              'evidence': 'mock',
            },
      ],
    });
  }

  @override
  Future<SettingsCatalog> changeSettings(SettingsChange change) async {
    final j = change.data;
    if (j['expectedConfigRevision'] != revision) {
      throw const GatewayFailure('修订已变化', code: 'config_revision_conflict');
    }
    commands.add(j);
    revision++;
    String? version;
    switch (change.action) {
      case 'save':
        version = 'v$revision';
        versions[version] = {
          'id': version,
          'name': j['name'],
          'profile': j['profile'],
          'createdAt': revision,
          'parent': j['parent'],
          'overrides': j['overrides'],
        };
      case 'activate' || 'restore':
        active = j['version'];
      case 'clearWork':
        patches.remove(j['work']);
      case 'setWork':
        patches[j['work']] = j['overrides'];
    }
    return modelSettings(work: j['work'], version: version);
  }

  @override
  Future<SettingsPreview> previewSettings(
    SettingsPreviewRequest request,
  ) async {
    if (offline) throw const GatewayFailure('服务已断开。');
    final j = request.data;
    final result = <Json>[];
    final errors = <Json>[];
    for (final r in request.roles) {
      final sources = <String, dynamic>{
        for (final k in modelFields) k: 'baseline',
      };
      final values = <String, dynamic>{
        'provider': 'fixture',
        'model': 'flash',
        'thinking': 'off',
        'inputLimitUnits': r.inputCeiling,
        'maxOutputTokens': 4096,
        'timeoutMs': 90000,
      };
      final disabled = <String, dynamic>{};
      for (final entry in {
        'workspace': j['workspaceDraft'] ?? versions[active]!['overrides'],
        'work': j['workDraft'] ?? patches[request.work],
        'task': j['temporary'],
      }.entries) {
        final fields = entry.value?['roles'][r.name] as Json?;
        if (fields == null) continue;
        for (final key in fields.keys) {
          sources[key] = entry.key;
          if (fields[key] == null) {
            values.remove(key);
          } else {
            values[key] = fields[key];
          }
        }
      }
      if (values['temperature'] != null && values['thinking'] != 'off') {
        if (sources['temperature'] == sources['thinking']) {
          errors.add({
            'role': r.name,
            'layer': sources['temperature'],
            'field': 'temperature',
            'code': 'samplingConflict',
            'message': '温度与思考模式冲突',
          });
          continue;
        }
        disabled['temperature'] = {
          'requested': values.remove('temperature'),
          'reason': '思考模式不发送温度',
        };
      }
      final p = ModelParameters.fromJson(r, values);
      result.add({
        'role': r.name,
        'parameters': values,
        'parameterDigest': p.digest,
        'sources': sources,
        'disabled': disabled,
        'capabilityVersion': 'v1',
        'operationTimeoutMs': null,
        'meter': 'systemAndPrompt',
        'samplingPolicy': {
          'temperature': values['temperature'] == null ? 'omit' : 'send',
          'topP': 'omit',
        },
      });
    }
    final wait = pending[result.lastOrNull?['parameters']['thinking']];
    if (wait != null) await wait.future;
    return SettingsPreview.fromJson({
      'kind': request.kind,
      'work': request.work,
      'requestDigest': request.digest,
      'version': active,
      'configRevision': revision,
      'conflicts': errors,
      'roles': result,
    });
  }
}
