import 'package:flutter/material.dart';
import 'package:novel_contracts/novel_contracts.dart';

import 'model_labels.dart';

const _sampling = {'temperature', 'topP'};

String parameterText(String field, Object? value) => switch (field) {
  _ when value == null => '不发送',
  'thinking' => thinkingLabel(value as String),
  'timeoutMs' => '${(value as num) / 1000} 秒',
  _ => '$value',
};

String? numberProblem(String field, String value, ModelRole role) {
  if (value.isEmpty) return null;
  final n = num.tryParse(value);
  if (n == null || !n.isFinite) return '请填写有效数字';
  return switch (field) {
    'temperature' => n < 0 || n > 2 ? '允许范围 0 至 2' : null,
    'topP' => n <= 0 || n > 1 ? '需大于 0 且不超过 1' : null,
    'inputLimitUnits' when n > role.inputCeiling =>
      '最多 ${role.inputCeiling} 单元',
    _ =>
      n < 1 || int.tryParse(value) == null || n > 9007199254740991
          ? '请填写正整数'
          : null,
  };
}

class RoleEditor extends StatelessWidget {
  const RoleEditor({
    super.key,
    required this.role,
    required this.fields,
    required this.snapshot,
    required this.capabilities,
    required this.conflicts,
    required this.onChange,
    required this.onReset,
  });
  final ModelRole role;
  // Numeric edits remain strings until the author finishes typing.
  final Json fields;
  final RoleSnapshot? snapshot;
  final List<ModelCapability> capabilities;
  final List<Json> conflicts;
  final void Function(String field, Object? value, {bool inherit}) onChange;
  final VoidCallback onReset;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final params = snapshot?.parameters.values;
    final sources = snapshot?.data['sources'];
    final disabled = snapshot?.data['disabled'];
    String? error(String key) =>
        conflicts.where((c) => c['field'] == key).firstOrNull?['message'];
    String actual(String key) {
      if (params == null) return '等待校验';
      return '${parameterText(key, params[key])} · ${sourceLabel(sources[key])}';
    }

    final models = {
      for (final c in capabilities) '${c.key.$1}/${c.key.$2}': c.key.$2,
    };
    final explicit = fields['model'] == null
        ? ''
        : "${fields['provider']}/${fields['model']}";
    if (!models.containsKey(explicit) && explicit.isNotEmpty) {
      models[explicit] = '${fields["model"]}（已停用）';
    }
    final selected = explicit.isEmpty && params != null
        ? "${params['provider']}/${params['model']}"
        : explicit;
    final modes = capabilities
        .where(
          (c) =>
              '${c.key.$1}/${c.key.$2}' == selected &&
              !{'documented', 'sdk'}.contains(c.data['evidence']),
        )
        .map((c) => c.key.$3)
        .toSet();
    final allowed = capabilities
        .where(
          (c) =>
              '${c.key.$1}/${c.key.$2}' == selected &&
              c.key.$3 == (fields['thinking'] ?? params?['thinking']),
        )
        .firstOrNull
        ?.data;
    final title = theme.textTheme.titleSmall;
    Widget numeric(String key) {
      final raw = fields[key]?.toString() ?? '';
      final skipped = fields.containsKey(key) && fields[key] == null;
      final invalid = numberProblem(key, raw, role) ?? error(key);
      final info = disabled?[key];
      final blocked =
          allowed != null &&
          raw.isEmpty &&
          switch (key) {
            'temperature' => allowed['temperatureAllowed'] != true,
            'topP' => allowed['topPMin'] == null,
            _ => false,
          };
      final hint = switch (key) {
        'temperature' => '0 至 2',
        'topP' =>
          allowed?['topPMin'] != null && allowed!['topPMin'] > 0
              ? '${allowed['topPMin']} 至 1'
              : '大于 0 且不超过 1',
        'maxOutputTokens' => 'token',
        'inputLimitUnits' => '最多 ${role.inputCeiling} 单元',
        _ => '毫秒',
      };
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextFormField(
            key: ValueKey('${role.name}-$key-$skipped'),
            initialValue: raw,
            enabled: !skipped && !blocked,
            keyboardType: TextInputType.numberWithOptions(
              decimal: _sampling.contains(key),
            ),
            onChanged: (value) =>
                onChange(key, value.trim(), inherit: value.trim().isEmpty),
            decoration: InputDecoration(
              isDense: true,
              border: const OutlineInputBorder(),
              labelText: fieldLabel(key),
              hintText: skipped ? '不发送' : '继承 · $hint',
              floatingLabelBehavior: FloatingLabelBehavior.always,
              helperText: info != null
                  ? '已停用 ${info["requested"]} · ${info["reason"]}'
                  : blocked
                  ? '当前模型与思考档位不支持此参数'
                  : '生效  ${actual(key)}',
              helperMaxLines: 5,
              errorText: invalid,
              errorMaxLines: 4,
            ),
          ),
          if (_sampling.contains(key))
            TextButton.icon(
              style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
              icon: Icon(
                skipped ? Icons.undo : Icons.do_not_disturb_alt,
                size: 16,
              ),
              label: Text(skipped ? '恢复继承' : '明确不发送'),
              onPressed: () => onChange(key, null, inherit: skipped),
            ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                roleLabel(role.name),
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            TextButton.icon(
              onPressed: fields.isEmpty ? null : onReset,
              icon: const Icon(Icons.restore, size: 17),
              label: const Text('恢复继承'),
            ),
          ],
        ),
        const SizedBox(height: 8),
        DropdownButtonFormField<String>(
          key: ValueKey('model-${role.name}-$explicit'),
          initialValue: explicit,
          isExpanded: true,
          decoration: InputDecoration(
            labelText: '模型',
            isDense: true,
            border: const OutlineInputBorder(),
            helperText: '生效  ${actual("model")}',
            helperMaxLines: 3,
            errorText: error('model'),
            errorMaxLines: 3,
          ),
          items: [
            const DropdownMenuItem(value: '', child: Text('继承模型')),
            for (final m in models.entries)
              DropdownMenuItem(
                value: m.key,
                child: Text(m.value, overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: (v) {
            if (v != null) onChange('model', v, inherit: v.isEmpty);
          },
        ),
        const SizedBox(height: 14),
        Text('思考模式', style: title),
        const SizedBox(height: 5),
        Wrap(
          spacing: 5,
          runSpacing: 2,
          children: [
            for (final mode in ['', ...ThinkingMode.values.map((m) => m.name)])
              ChoiceChip(
                visualDensity: VisualDensity.compact,
                showCheckmark: true,
                label: Text(mode.isEmpty ? '继承' : thinkingLabel(mode)),
                selected: (fields['thinking'] ?? '') == mode,
                onSelected:
                    mode.isEmpty || modes.contains(mode) || selected.isEmpty
                    ? (_) => onChange('thinking', mode, inherit: mode.isEmpty)
                    : null,
              ),
          ],
        ),
        Text(
          error('thinking') ?? '生效  ${actual("thinking")}',
          style: theme.textTheme.bodySmall?.copyWith(
            color: error('thinking') == null ? null : theme.colorScheme.error,
          ),
        ),
        if (modes.length < ThinkingMode.values.length && selected.isNotEmpty)
          const Text('未通过该模型请求校验的档位已禁用。'),
        if (snapshot?.outputWarning case final String warning)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(warning, style: theme.textTheme.bodySmall),
          ),
        if (allowed != null && allowed['evidence'] == 'mock')
          Text('该组合仅通过模拟验证。', style: theme.textTheme.bodySmall),
        const SizedBox(height: 12),
        if (params != null)
          Container(
            width: double.infinity,
            decoration: BoxDecoration(
              color: theme.colorScheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(12),
            ),
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('单次预算', style: title),
                Text(
                  '输入上限 ${params["inputLimitUnits"]} 个 UTF-16 单元 · ${snapshot!.data["meter"] == "chapterJson" ? "章节 JSON" : "系统与提示词"}',
                ),
                Text(
                  '输出上限 ${params["maxOutputTokens"]} token · 超时 ${parameterText("timeoutMs", params["timeoutMs"])}',
                ),
                if (snapshot!.data['operationTimeoutMs'] != null)
                  Text(
                    '整步时限 ${parameterText("timeoutMs", snapshot!.data["operationTimeoutMs"])}',
                  ),
                Text(
                  '温度 ${parameterText("temperature", params["temperature"])} · topP ${parameterText("topP", params["topP"])}',
                ),
                for (final k in _sampling)
                  if (disabled[k] != null)
                    Text('${fieldLabel(k)}已停用 · ${disabled[k]["reason"]}'),
              ],
            ),
          ),
        const SizedBox(height: 4),
        ExpansionTile(
          key: ValueKey('advanced-${role.name}'),
          initiallyExpanded: conflicts.isNotEmpty,
          maintainState: true,
          title: Text('高级参数', style: title),
          subtitle: const Text('留空继承上层值'),
          tilePadding: EdgeInsets.zero,
          expandedCrossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: 12),
            for (final key in [
              'temperature',
              'topP',
              'inputLimitUnits',
              'maxOutputTokens',
              'timeoutMs',
            ])
              Padding(
                padding: const EdgeInsets.only(bottom: 16),
                child: numeric(key),
              ),
            const Text('温度与 topP 只能指定一项。超时按毫秒填写。'),
          ],
        ),
      ],
    );
  }
}
