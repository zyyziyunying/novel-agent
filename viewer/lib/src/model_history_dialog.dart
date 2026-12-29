import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:novel_contracts/novel_contracts.dart';

import 'library_gateway.dart';
import 'model_labels.dart';

/// Every path is a historical read. Never resolve missing data using today's settings.
Future<void> showModelHistory(
  BuildContext context,
  ScopedGateway gateway, {
  required String? work,
  String? bindingId,
  Json? binding,
  String? kind,
  String? product,
}) {
  Future<_History?> load({bool refresh = false}) async {
    final origin = work != null && kind != null && product != null
        ? await gateway.modelOrigin(work, kind, product)
        : null;
    final id = bindingId ?? binding?['id'] ?? origin?['binding'];
    if (id == null) return null;
    final record = binding != null && !refresh
        ? binding
        : await gateway.modelBinding(id, work: work);
    final preview = SettingsPreview.fromJson(record['preview']);
    if (record['work'] != work ||
        record['id'] != id ||
        origin != null && origin['binding'] != id ||
        preview.data['work'] != work ||
        preview.data['kind'] != record['kind'] ||
        !preview.valid ||
        record['attempts'] is! List ||
        record['skips'] is! List ||
        record['products'] is! List ||
        record['created'] is! int ||
        record['request'] is! Json) {
      throw const FormatException('任务绑定与来源不匹配。');
    }
    final roles = preview.roles.map((r) => r.role.name).toSet();
    for (final a in record['attempts']) {
      if (a['binding'] != id || !roles.contains(a['role'])) {
        throw const FormatException('调用尝试与来源不匹配。');
      }
    }
    return _History(gateway, record, preview, origin?['seq'], product);
  }

  Future<_History?>? future;
  bool refresh = false;
  return showDialog<void>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => _Frame(
        title: '模型调用详情',
        onRefresh: () => setState(() {
          refresh = true;
          future = null;
        }),
        body: FutureBuilder<_History?>(
          future: future ??= load(refresh: refresh),
          builder: (context, s) {
            if (s.hasError) {
              return const Center(child: Text('未能核对调用记录，请检查连接和作品后刷新。'));
            }
            if (s.connectionState != ConnectionState.done) {
              return const Center(child: CircularProgressIndicator());
            }
            return s.data?.build(context) ??
                const Center(
                  child: Text(
                    '历史参数未知\n该产物没有可追溯的模型调用记录。',
                    textAlign: TextAlign.center,
                  ),
                );
          },
        ),
      ),
    ),
  );
}

class _Frame extends StatelessWidget {
  const _Frame({required this.title, required this.body, this.onRefresh});
  final String title;
  final Widget body;
  final VoidCallback? onRefresh;

  @override
  Widget build(BuildContext context) {
    final compact = MediaQuery.sizeOf(context).width < 560;
    return Dialog(
      insetPadding: EdgeInsets.all(compact ? 10 : 32),
      child: SizedBox(
        width: 720,
        height: 740,
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            compact ? 14 : 24,
            12,
            compact ? 14 : 24,
            16,
          ),
          child: Column(
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      title,
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                  ),
                  if (onRefresh != null)
                    IconButton(
                      icon: const Icon(Icons.refresh),
                      tooltip: '刷新调用记录',
                      onPressed: onRefresh,
                    ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    tooltip: '关闭$title',
                    onPressed: () => Navigator.pop(context),
                  ),
                ],
              ),
              const Divider(),
              Expanded(child: body),
            ],
          ),
        ),
      ),
    );
  }
}

String _date(int time) => DateTime.fromMillisecondsSinceEpoch(
  time,
).toLocal().toString().split('.').first;
String _time(Object? value) => value is int ? '$value 毫秒' : '未知';
String _status(Object? status) => switch (status) {
  'running' => '进行中',
  'completed' => '已完成',
  'failed' => '失败',
  'interrupted' => '已中断',
  _ => '状态未知',
};

class _History {
  _History(this.gateway, this.record, this.preview, this.focus, this.product);
  final ScopedGateway gateway;
  final Json record;
  final SettingsPreview preview;
  final int? focus;
  final String? product;
  String? get work => record['work'];
  String get id => record['id'];
  bool get fixture => record['provider'] == 'fixture/local';
  late final attempts = (record['attempts'] as List).cast<Json>();
  late final skips = (record['skips'] as List).cast<Json>();

  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final version = preview.data['version'];
    final req = record['request'] as Json;
    final reused = skips.where((s) => s['reason'] == 'reused').length;
    final failed = attempts
        .where((a) => {'failed', 'interrupted'}.contains(a['status']))
        .length;
    return ListView(
      padding: const EdgeInsets.only(bottom: 12),
      children: [
        if (fixture)
          Container(
            margin: const EdgeInsets.only(bottom: 12),
            decoration: BoxDecoration(
              color: colors.tertiaryContainer,
              borderRadius: BorderRadius.circular(12),
            ),
            padding: const EdgeInsets.all(12),
            child: Text(
              '演示模型 · 本地生成，未发送到供应商',
              style: theme.textTheme.labelLarge?.copyWith(
                color: colors.onTertiaryContainer,
              ),
            ),
          ),
        Text(
          '${roleLabel(record['kind'])} · ${attempts.length} 次尝试${failed > 0 ? ' · $failed 次未完成' : ''}${reused > 0 ? ' · $reused 次复用' : ''}',
          style: theme.textTheme.titleMedium,
        ),
        const SizedBox(height: 4),
        Text(
          '${version == compatibilityVersion ? '0.3.0 兼容方案' : version} · 配置修订 ${preview.data['configRevision']}',
        ),
        Text(
          '${_date(record['created'])} · ${work == null ? '未关联作品' : '作品 $work'}',
          style: theme.textTheme.bodySmall,
        ),
        if (record['rollingAlias'] == true) const Text('使用滚动别名，重试时底层模型版本可能变化。'),
        const SizedBox(height: 12),
        for (final role in preview.roles) _role(context, role),
        if ((record['result']?['text'] ?? record['result']?['advice'])
            case final String content)
          ExpansionTile(
            title: const Text('查看当时的结果'),
            children: [
              Align(
                alignment: Alignment.centerLeft,
                child: SelectableText(content),
              ),
            ],
          ),
        const SizedBox(height: 8),
        ExpansionTile(
          title: const Text('任务与产物来源'),
          tilePadding: const EdgeInsets.symmetric(horizontal: 8),
          expandedCrossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SelectableText('请求编号  ${req['id'] ?? req['requestId'] ?? '未指定'}'),
            SelectableText('绑定编号  $id'),
            SelectableText('提示模板  ${record['template']}'),
            if (req['previousTask'] != null)
              SelectableText('原任务  ${req['previousTask']}'),
            if (record['previous'] != null)
              TextButton(
                onPressed: () => showModelHistory(
                  context,
                  gateway,
                  work: work,
                  bindingId: record['previous'],
                ),
                child: const Text('查看原任务调用'),
              ),
            _Rows(
              (record['products'] as List).cast<Json>(),
              (p) => SelectableText(
                '${switch (p['kind']) {
                  'proposal' => '提案',
                  'memory' => '记忆节点',
                  'plan' => '规划版本',
                  'discussion' => '讨论回复',
                  'summary' => '摘要',
                  _ => p['kind'],
                }} · ${p['seq'] == null ? '复用' : '尝试 #${p['seq']}'}\n${p['product']}',
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _role(BuildContext context, RoleSnapshot snapshot) {
    final name = snapshot.role.name;
    final roleAttempts = attempts.where((a) => a['role'] == name).toList();
    final skipped = skips.where((s) => s['role'] == name).toList();
    final rows = [...roleAttempts, ...skipped];
    // Jump directly to the requested chapter, even in a long memory rebuild.
    final position = rows.indexWhere(
      (r) =>
          focus != null && r['seq'] == focus ||
          product != null && r['product'] == product,
    );
    if (position > 0) rows.insert(0, rows.removeAt(position));
    final p = snapshot.parameters.values;
    final state = roleAttempts.isEmpty
        ? skipped.isEmpty
              ? '未记录调用'
              : skipped.first['reason'] == 'reused'
              ? '已复用'
              : '已跳过'
        : '${roleAttempts.length} 次 · ${_status(roleAttempts.last['status'])}';
    final theme = Theme.of(context);
    return Card.outlined(
      margin: const EdgeInsets.only(bottom: 8),
      clipBehavior: Clip.antiAlias,
      child: ExpansionTile(
        shape: const Border(),
        initiallyExpanded: position >= 0,
        tilePadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        title: Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          children: [
            Text(roleLabel(name), style: theme.textTheme.titleMedium),
            Text(
              state,
              style: theme.textTheme.labelLarge?.copyWith(
                color: theme.colorScheme.primary,
              ),
            ),
          ],
        ),
        subtitle: Text(
          '${roleAttempts.isEmpty ? '预览 · ' : ''}${p['model']} · 思考${thinkingLabel(p['thinking'])}',
        ),
        expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
        childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
        children: [
          if (roleAttempts.isEmpty && skipped.isEmpty)
            const Text('仅记录了任务配置，未记录此角色的调用。'),
          _Rows(
            rows,
            (entry) => entry.containsKey('attempt')
                ? _attempt(context, entry, snapshot)
                : _skip(context, entry),
          ),
          const Divider(),
          Text('冻结参数与来源', style: theme.textTheme.titleSmall),
          _Parameters(snapshot),
        ],
      ),
    );
  }

  Widget _skip(BuildContext context, Json skip) {
    if (skip['reason'] == 'not_required') {
      return const Text('本次无需目录选材，未调用选材模型。');
    }
    final origin = skip['origin'];
    final summary = skip['role'] == 'summary';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(summary ? '沿用已有摘要，未重新生成。' : '复用原记忆事件 · ${skip['product']}'),
        if (origin == null)
          const Text('原始提取参数未知。')
        else
          TextButton.icon(
            onPressed: () => showModelHistory(
              context,
              gateway,
              work: work,
              bindingId: summary ? origin['binding'] : null,
              kind: summary ? null : 'memory',
              product: summary ? null : origin,
            ),
            icon: const Icon(Icons.history),
            label: Text(summary ? '查看原摘要调用' : '查看原记忆提取'),
          ),
      ],
    );
  }

  Widget _attempt(BuildContext context, Json a, RoleSnapshot role) {
    final usage = a['usage'] as Json? ?? const <String, dynamic>{};
    final actual = usage['attempt'] as Json?;
    final sent = actual?['sent'];
    final target = a['target'] as String;
    final chapter = RegExp(r'^chapter-(\d+)$').firstMatch(target);
    final label = chapter == null ? '' : '第 ${chapter[1]} 章 · ';
    final isCurrent = a['seq'] == focus;
    final cost = usage['estimatedCost'];
    final theme = Theme.of(context);
    final warning = {'failed', 'interrupted'}.contains(a['status']);
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
      initiallyExpanded: isCurrent || attempts.length == 1,
      title: Text(
        '$label第 ${a['attempt']} 次 · ${_status(a['status'])}${isCurrent ? ' · 此产物' : ''}',
        style: theme.textTheme.titleSmall?.copyWith(
          color: warning ? theme.colorScheme.error : null,
        ),
      ),
      subtitle: Text('尝试 #${a['seq']} · ${_date(a['started'])}'),
      children: [
        if (a['reason'] != null)
          Text(
            _reason(a['reason']),
            style: TextStyle(color: theme.colorScheme.error),
          ),
        if (!fixture) ...[
          Text(switch (sent) {
            true =>
              '已发送 · 等待 ${_time(actual?['queueMs'])} · 耗时 ${_time(actual?['elapsedMs'])}',
            false => '未发出请求',
            _ => '发送状态未知',
          }),
          if (warning && sent != false) const Text('请求可能已计费，重试前请先核对结果。'),
          if (actual?['httpStatus'] != null)
            Text(
              'HTTP ${actual!['httpStatus']} · 返回模型 ${actual['responseModel'] ?? '未知'}',
            ),
          if (actual?['finishReason'] != null)
            Text('结束原因  ${actual!['finishReason']}'),
          if (sent == true) _WireCheck(role, actual!),
        ],
        Text(
          '输入计量  ${a['units']} / ${role.parameters.values['inputLimitUnits']} UTF-16',
        ),
        if (!fixture) ...[
          const SizedBox(height: 8),
          Text(
            '输入 ${usage['inputTokens'] ?? '未知'} · 输出 ${usage['outputTokens'] ?? '未知'} token',
          ),
          Text(
            '缓存命中 ${usage['cachedInputTokens'] ?? '未知'} · 未命中 ${usage['uncachedInputTokens'] ?? '未知'} token',
          ),
          Text('思考 ${usage['reasoningTokens'] ?? '未知'} token，计入输出'),
          if (cost is num) ...[
            Text('参考费用  ${cost.toStringAsFixed(8)} ${usage['currency']}'),
            Text(
              '${usage['priceVersion']}${usage['cachedInputTokens'] == null ? ' · 缓存未知，按未命中估算' : ''}',
              style: theme.textTheme.bodySmall,
            ),
          ] else
            const Text('参考费用未知'),
        ],
        Text('输入可能包含正文和资料，仅在本机按需查看。', style: theme.textTheme.bodySmall),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: () => _openInput(context, a),
            icon: const Icon(Icons.description_outlined),
            label: Text(sent == true ? '查看输入与发送消息' : '查看本次输入'),
          ),
        ),
      ],
    );
  }

  void _openInput(BuildContext context, Json attempt) {
    // Fetch on explicit intent, then verify the identity before showing text.
    late final pending = gateway
        .modelBinding(id, work: work, inputs: true)
        .then((data) {
          if (data['id'] != id || data['work'] != work) {
            throw const FormatException();
          }
          final fresh = (data['attempts'] as List).singleWhere(
            (v) => v['seq'] == attempt['seq'],
          );
          for (final k in ['binding', 'role', 'target', 'input', 'wire']) {
            if (fresh[k] != attempt[k]) throw const FormatException();
          }
          return fresh as Json;
        });
    showDialog<void>(
      context: context,
      builder: (context) => _Frame(
        title: '尝试 #${attempt['seq']} · 输入',
        body: FutureBuilder<Json>(
          future: pending,
          builder: (context, s) {
            if (s.hasError) return const Text('无法核对本次输入，请刷新后重试。');
            if (!s.hasData) {
              return const Center(child: CircularProgressIndicator());
            }
            const json = JsonEncoder.withIndent('  ');
            return ListView(
              children: [
                if (s.data!['messages'] != null)
                  ExpansionTile(
                    title: const Text('已校验的请求消息'),
                    children: [
                      SelectableText(json.convert(s.data!['messages'])),
                    ],
                  ),
                Text('任务输入', style: Theme.of(context).textTheme.titleMedium),
                SelectableText(json.convert(s.data!['data'])),
              ],
            );
          },
        ),
      ),
    );
  }
}

String _reason(String code) => switch (code) {
  'service_interrupted' => '服务中断，未能确认本次结果。',
  'transport' => '与供应商的连接中断。',
  'timeout' => '等待模型回复超时。',
  'request_rejected' => '发送前校验未通过。',
  'http_429' => '请求受到限流（HTTP 429）。',
  'invalid_output' || 'invalid_response' || 'incomplete' => '模型返回的结果无效或不完整。',
  _ => '失败原因 · $code',
};

class _Rows extends StatefulWidget {
  const _Rows(this.rows, this.item);
  final List<Json> rows;
  final Widget Function(Json) item;
  @override
  State<_Rows> createState() => _RowsState();
}

class _RowsState extends State<_Rows> {
  int count = 10;
  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      for (final row in widget.rows.take(count)) widget.item(row),
      if (widget.rows.length > count)
        TextButton(
          onPressed: () => setState(() => count += 10),
          child: Text('查看更多 · 还剩 ${widget.rows.length - count} 条'),
        ),
    ],
  );
}

class _Parameters extends StatelessWidget {
  const _Parameters(this.snapshot);
  final RoleSnapshot snapshot;

  @override
  Widget build(BuildContext context) {
    final data = snapshot.data, p = snapshot.parameters.values;
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final field in modelFields)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  flex: 3,
                  child: Text(
                    fieldLabel(field),
                    style: theme.textTheme.bodySmall,
                  ),
                ),
                Expanded(
                  flex: 5,
                  child: Text(switch (field) {
                    'thinking' => thinkingLabel(p[field]),
                    'maxOutputTokens' => '${p[field]} token',
                    'inputLimitUnits' => '${p[field]} UTF-16',
                    'timeoutMs' => _time(p[field]),
                    _ => p[field]?.toString() ?? '不发送',
                  }),
                ),
                Expanded(
                  flex: 3,
                  child: Text(
                    sourceLabel(data['sources'][field]),
                    textAlign: TextAlign.end,
                    style: theme.textTheme.bodySmall,
                  ),
                ),
              ],
            ),
          ),
        for (final field in (data['disabled'] as Json).entries)
          Text(
            '${fieldLabel(field.key)} ${field.value['requested']} 已停用 · ${field.value['reason']}',
          ),
        Text(
          '计量范围 · ${data['meter'] == 'chapterJson' ? '章节 JSON' : '系统要求与提示词'}',
        ),
        if (data['operationTimeoutMs'] != null)
          Text('整步超时 · ${_time(data['operationTimeoutMs'])}'),
        Text(
          '能力版本 · ${data['capabilityVersion']}',
          style: theme.textTheme.bodySmall,
        ),
      ],
    );
  }
}

class _WireCheck extends StatelessWidget {
  const _WireCheck(this.snapshot, this.actual);
  final RoleSnapshot snapshot;
  final Json actual;

  @override
  Widget build(BuildContext context) {
    final request = actual['request'] as Json?;
    if (request == null) return const Text('未记录实际请求参数。');
    final p = snapshot.parameters.values;
    final expected = {
      'model': p['model'],
      'thinking': p['thinking'] == 'off' ? 'disabled' : 'enabled',
      'reasoning_effort': p['thinking'] == 'off' ? null : p['thinking'],
      'temperature': p['temperature'],
      'top_p': p['topP'],
      'max_tokens': p['maxOutputTokens'],
    };
    final thinking = (request['thinking'] as Json?)?['type'];
    final sent = {
      for (final field in expected.keys)
        field: field == 'thinking' ? thinking : request[field],
    };
    final same =
        actual['parameterDigest'] == snapshot.parameters.digest &&
        expected.keys.every((k) => expected[k] == sent[k]);
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
      title: Text(
        same ? '发送参数与冻结预览一致' : '发送参数与冻结预览不一致',
        style: Theme.of(context).textTheme.labelLarge?.copyWith(
          color: same ? null : Theme.of(context).colorScheme.error,
        ),
      ),
      children: [
        for (final field in expected.keys)
          Text(
            '$field  ${sent[field] ?? '未发送'}${expected[field] != sent[field] ? ' · 预览 ${expected[field] ?? '未发送'}' : ''}',
          ),
      ],
    );
  }
}
