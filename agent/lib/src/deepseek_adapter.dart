part of 'model.dart';

const _flash = 'deepseek-flash';
const _pro = 'deepseek-v4-pro';
const _adapterVersion = 'deepseek-chat-genkit-1.0.0-20261228';

/// The two supported aliases are verified through Genkit and mock HTTP only.
/// An existing service alias retains the original off-only request shape.
ModelSettings deepSeekSettings({
  String serviceModel = _flash,
  String mode = 'offline',
}) {
  final models = {_flash, _pro, serviceModel};
  return ModelSettings(
    serviceModel: serviceModel,
    mode: mode,
    capabilities: [
      for (final model in models)
        for (final effort in ThinkingMode.values)
          if (model == _flash || model == _pro || effort == ThinkingMode.off)
            _capability(model, effort),
    ],
  );
}

ModelCapability _capability(String model, ThinkingMode effort) {
  final off = effort == ThinkingMode.off;
  final known = model == _flash || model == _pro;
  return ModelCapability.fromJson({
    'provider': 'deepseek',
    'model': model,
    'thinking': effort.name,
    'temperatureAllowed': known && off,
    'topPMin': model == _flash && !off
        ? 0.95
        : model == _pro && off
        ? 0
        : null,
    'maxOutputTokens': 393216,
    'timeoutMs': 90000,
    'interface': 'chat.completions',
    'adapter': 'genkit_openai-1.0.0',
    'evidence': known ? 'mock' : 'baseline',
    'version': known ? _adapterVersion : compatibilityVersion,
  });
}

/// Only server-owned policy can authorize a wire combination. Never trust a
/// caller's capability claims or silently fill a missing task role.
Map<ModelRole, RoleSnapshot> _verifiedRoles(
  String serviceModel,
  SettingsPreview? preview,
) {
  final settings = deepSeekSettings(
    serviceModel: serviceModel,
    mode: 'configured',
  );
  final selected =
      preview ??
      settings.preview(SettingsPreviewRequest.fromJson({'kind': 'settings'}));
  if (!selected.valid) throw const FormatException('配置冲突，不能调用模型');
  if (preview != null) {
    final check = settings.preview(
      SettingsPreviewRequest.fromJson({
        'kind': 'settings',
        'temporary': {
          'roles': {
            for (final r in selected.roles) r.role.name: r.parameters.values,
          },
        },
      }),
    );
    if (!check.valid) throw const FormatException('模型组合或预算未通过服务端校验');
    for (final r in selected.roles) {
      final expected = check.roles.singleWhere((s) => s.role == r.role);
      if (expected.parameters.digest != r.parameters.digest ||
          expected.data['capabilityVersion'] != r.data['capabilityVersion'] ||
          expected.data['meter'] != r.data['meter'] ||
          expected.data['operationTimeoutMs'] != r.data['operationTimeoutMs']) {
        throw const FormatException('模型能力或输入规则已变化，请重新预览');
      }
    }
  }
  return Map.unmodifiable({for (final r in selected.roles) r.role: r});
}

extension RoleLimits on NovelModel {
  int inputLimitFor(ModelRole role) {
    final adapter = this;
    return adapter is DeepSeekNovelModel
        ? adapter.forRole(role).parameters.values['inputLimitUnits'] as int
        : role.inputCeiling;
  }

  String roleProvider(ModelRole role) {
    final adapter = this;
    return adapter is DeepSeekNovelModel ? adapter.providerFor(role) : name;
  }
}

final class DeepSeekFailure extends FormatException {
  DeepSeekFailure(this.usage) : super('模型请求失败或结果不完整');
  final Json usage;
}

extension _RoleGeneration on DeepSeekNovelModel {
  Future<R> _generate<T extends Object, R>(
    ModelRole role, {
    required String system,
    required String prompt,
    required SchemanticType<T> schema,
    required R Function(T, Json) decode,
    bool legacyWorkspace = false,
  }) async {
    final snapshot = forRole(role);
    final p = snapshot.parameters.values;
    final units =
        prompt.length + (role == ModelRole.memory ? 0 : system.length);
    if (!legacyWorkspace && units > p['inputLimitUnits']) {
      throw const FormatException('必要输入超过角色预算，未发出请求');
    }
    final options = OpenAIChatOptions(
      maxTokens: p['maxOutputTokens'],
      reasoningEffort: p['thinking'] == 'off' ? 'none' : p['thinking'],
      temperature: (p['temperature'] as num?)?.toDouble(),
      topP: (p['topP'] as num?)?.toDouble(),
    );
    final attempt = _Attempt(snapshot, ++_counter.value, beforeSend);
    try {
      final response = await runZoned(
        () => _ai.generate(
          model: deepSeek.model(p['model']),
          system: system,
          prompt: prompt,
          outputSchema: schema,
          outputFormat: 'json',
          config: options,
        ),
        zoneValues: {_attemptKey: attempt},
      ).timeout(Duration(milliseconds: p['timeoutMs']));
      if (attempt.failure != null ||
          !attempt.sent ||
          response.finishReason != FinishReason.stop ||
          response.output == null) {
        throw const FormatException('模型未返回完整结果');
      }
      final usage = attempt.record();
      final result = decode(response.output!, usage);
      _notify(usage);
      return result;
    } on Object catch (error) {
      attempt.failure ??= error is TimeoutException
          ? 'timeout'
          : 'invalid_output';
      final usage = attempt.record();
      _notify(usage);
      throw DeepSeekFailure(usage);
    } finally {
      attempt.closed = true;
    }
  }
}

/// The SDK may start concurrent calls and may retry. Only the first send in
/// this asynchronous invocation is eligible to reach the underlying client.
final _attemptKey = Object();

final class _Counter {
  int value = 0;
}

final class _Attempt {
  _Attempt(this.snapshot, this.sequence, this.beforeSend);
  final void Function(ModelRole, List)? beforeSend;
  final RoleSnapshot snapshot;
  final int sequence;
  final started = DateTime.now().toUtc();
  final clock = Stopwatch()..start();
  bool sent = false, closed = false;
  int? queueMs, status;
  String? failure, finish, responseModel, systemFingerprint;
  Json counters = const {};
  Json? wire;

  Json record() {
    final p = snapshot.parameters.values;
    return Map.unmodifiable({
      ...counters,
      'attempt': Map<String, dynamic>.unmodifiable({
        'sequence': sequence,
        'role': snapshot.role.name,
        'model': p['model'],
        'thinking': p['thinking'],
        'parameterDigest': snapshot.parameters.digest,
        'capabilityVersion': snapshot.data['capabilityVersion'],
        'startedAt': started.toIso8601String(),
        'sent': sent,
        'queueMs': queueMs,
        'elapsedMs': sent ? clock.elapsedMilliseconds - queueMs! : null,
        'request': wire,
        'status': failure ?? 'completed',
        'httpStatus': status,
        'finishReason': finish,
        'responseModel': responseModel,
        'systemFingerprint': systemFingerprint,
      }),
    });
  }
}
