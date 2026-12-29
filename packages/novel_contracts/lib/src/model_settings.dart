import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'v2/validation.dart';
import 'workspace.dart';

part 'model_settings/requests.dart';
part 'model_settings/snapshots.dart';

/// Historical CNY rates per million tokens. See the S2 price snapshot.
/// Used consistently by the offline preview and actual usage estimate.
const referencePriceVersion = 'deepseek-peak-2026-12-28';
const referenceRates = {
  'deepseek-flash': (hit: 0.04, miss: 2, output: 8),
  'deepseek-v4-pro': (hit: 0.30, miss: 9, output: 27),
};

/// A model invocation, independent of workflow steps and local replay.
enum ModelRole {
  plan,
  selection,
  write,
  edit,
  continuity,
  style,
  memory,
  impactAdvice,
  summary,
  blurb,
  document,
  discussion;

  static ModelRole parse(Object? key) => values.byName(choice(key, names));
  static final names = Set<String>.unmodifiable(
    values.map((role) => role.name),
  );

  int get inputCeiling => switch (this) {
    memory || impactAdvice => 24000,
    summary || blurb || document => 16000,
    _ => 32000,
  };
}

enum ThinkingMode { off, low, high, max }

enum SettingLayer { baseline, workspace, work, task }

const _budgets = {'maxOutputTokens', 'inputLimitUnits', 'timeoutMs'};
const _sampling = {'temperature', 'topP'};
const modelFields = {
  'provider',
  'model',
  'thinking',
  ..._sampling,
  ..._budgets,
};
final _thinkingNames = ThinkingMode.values.map((m) => m.name).toSet();

Json _freeze(Json value) => immutableJson(value) as Json;

void _modelId(Object? value) {
  if (!RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]*$').hasMatch(identifier(value))) {
    throw const FormatException('需要模型或供应商标识');
  }
}

num _sample(String field, Object? value) {
  if (value is! num ||
      !value.isFinite ||
      (field == 'temperature'
          ? value < 0 || value > 2
          : value <= 0 || value > 1)) {
    throw FormatException('采样参数越界 $field');
  }
  // JSON 1 and 1.0 must hash identically on the VM and Web.
  return value == value.toInt() ? value.toInt() : value;
}

Json _parameters(ModelRole role, Object? value, {required bool complete}) {
  final input = objectWithOptional(
    value,
    complete ? {'provider', 'model', 'thinking', ..._budgets} : {},
    modelFields,
  );
  if (input.containsKey('provider') != input.containsKey('model')) {
    throw const FormatException('须同时选择供应商和模型');
  }
  final result = <String, dynamic>{...input};
  for (final MapEntry(:key, :value) in input.entries) {
    switch (key) {
      case 'provider' || 'model':
        _modelId(value);
      case 'thinking':
        choice(value, _thinkingNames);
      case 'temperature' || 'topP':
        if (value != null || complete) result[key] = _sample(key, value);
      default:
        final n = integer(value, minimum: 1);
        if (n > 9007199254740991 ||
            key == 'inputLimitUnits' && n > role.inputCeiling) {
          throw FormatException('预算越界 ${role.name}.$key');
        }
    }
  }
  if (complete &&
      result['temperature'] != null &&
      (result['topP'] != null || result['thinking'] != 'off')) {
    throw const FormatException('生效采样项与模式冲突');
  }
  return _freeze(result);
}

/// Map membership distinguishes inheritance, an explicit null and a value.
final class ModelOverrides {
  ModelOverrides.fromJson(Object? value)
    : roles = Map.unmodifiable({
        for (final e in objectWithOptional(
          object(value, {'roles'})['roles'],
          {},
          ModelRole.names,
        ).entries)
          ModelRole.parse(e.key): _parameters(
            ModelRole.parse(e.key),
            e.value,
            complete: false,
          ),
      });
  static final empty = ModelOverrides.fromJson({'roles': <String, dynamic>{}});
  final Map<ModelRole, Json> roles;
  Json toJson() => {
    'roles': {for (final e in roles.entries) e.key.name: e.value},
  };
}

/// Effective values omit unsent sampling options. Origins are deliberately
/// outside the digest, as are the work, role, template and profile version.
final class ModelParameters {
  ModelParameters.fromJson(ModelRole role, Object? value)
    : values = _parameters(role, value, complete: true);
  final Json values;
  Json toJson() => values;
  late final String digest = sha256
      .convert(utf8.encode(jsonEncode(sortedJson(values))))
      .toString();
}

/// An entry describes one verified combination, not a wildcard for a model.
/// topPMin = null disables explicit topP, zero means (0,1].
final class ModelCapability {
  ModelCapability.fromJson(Object? value)
    : data = _freeze(
        object(value, {
          'provider',
          'model',
          'thinking',
          'temperatureAllowed',
          'topPMin',
          'maxOutputTokens',
          'timeoutMs',
          'evidence',
          'version',
          'interface',
          'adapter',
        }),
      ) {
    _modelId(data['provider']);
    _modelId(data['model']);
    choice(data['thinking'], _thinkingNames);
    for (final k in ['version', 'interface', 'adapter']) {
      identifier(data[k]);
    }
    choice(data['evidence'], {'baseline', 'documented', 'sdk', 'mock', 'live'});
    for (final k in ['maxOutputTokens', 'timeoutMs']) {
      integer(data[k], minimum: 1);
    }
    if (data['temperatureAllowed'] is! bool ||
        data['thinking'] != 'off' && data['temperatureAllowed'] == true) {
      throw const FormatException('模型温度规则无效');
    }
    final p = data['topPMin'];
    if (p != null && (p is! num || p < 0 || p > 1)) {
      throw const FormatException('topP 规则无效');
    }
  }
  final Json data;
  (String, String, String) get key =>
      (data['provider'], data['model'], data['thinking']);
  Json toJson() => data;
}
