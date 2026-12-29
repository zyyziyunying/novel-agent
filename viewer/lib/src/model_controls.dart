import 'package:flutter/material.dart';
import 'package:novel_contracts/novel_contracts.dart';

import 'connection_settings.dart';
import 'gateway.dart';
import 'library_gateway.dart';
import 'model_history_dialog.dart';
import 'model_preview_dialog.dart';
import 'model_labels.dart';

/// Keep the draft in the caller, scoped to the operation it will accompany.
class ModelOptions extends StatelessWidget {
  const ModelOptions({
    super.key,
    required this.gateway,
    required this.work,
    required this.kind,
    required this.value,
    required this.onChanged,
    this.note,
    this.enabled = true,
    this.label = '参数预览',
  });
  final ScopedGateway gateway;
  final String? work, note;
  final String kind, label;
  final bool enabled;
  final GenerationSettings? value;
  final ValueChanged<GenerationSettings?> onChanged;

  @override
  Widget build(BuildContext context) {
    final settings = value;
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        TextButton.icon(
          onPressed: !enabled
              ? null
              : () async {
                  final title = AgentConnectionSettings.maybeOf(context)
                      ?.controller
                      ?.workspace
                      ?.works
                      .where((w) => w.id == work)
                      .firstOrNull
                      ?.title;
                  final preview = await showModelPreview(
                    context,
                    gateway,
                    kind: kind,
                    title: title,
                    work: work,
                    initial: settings,
                    note: note,
                  );
                  if (preview != null && context.mounted) onChanged(preview);
                },
          icon: const Icon(Icons.tune, size: 18),
          label: Text(label),
        ),
        if (settings != null) ...[
          Text(
            '${settings.data.containsKey("temporary") ? "仅本次" : "已核对"} · 配置 r${settings.data["configRevision"]}',
            style: Theme.of(context).textTheme.labelMedium,
          ),
          IconButton(
            tooltip: '取消本次设置，恢复继承',
            onPressed: enabled ? () => onChanged(null) : null,
            icon: const Icon(Icons.close, size: 17),
          ),
        ],
      ],
    );
  }
}

class ModelRecordsDialog extends StatefulWidget {
  const ModelRecordsDialog({
    super.key,
    required this.gateway,
    this.work,
    this.title,
  });
  final ScopedGateway gateway;
  final String? work, title;
  @override
  State<ModelRecordsDialog> createState() => _ModelRecordsDialogState();
}

class _ModelRecordsDialogState extends State<ModelRecordsDialog> {
  final records = <Json>[];
  bool loading = false;
  late String? work = widget.work;
  String? cursor, error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load({bool more = false}) async {
    if (loading) return;
    setState(() {
      loading = true;
      error = null;
      if (!more) {
        records.clear();
        cursor = null;
      }
    });
    try {
      final page = await widget.gateway.modelHistory(
        work: work,
        before: cursor,
      );
      if (!mounted) return;
      cursor = page['before'];
      records.addAll((page['records'] as List).cast<Json>());
    } catch (e) {
      error = e is GatewayFailure ? e.message : '读取调用记录失败，请刷新。';
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  Widget _record(Json row) {
    final time = DateTime.fromMillisecondsSinceEpoch(
      row['created'],
    ).toString().substring(0, 19);
    final attempts = row['attempts'] as List;
    final failed = attempts.where((a) => a['status'] == 'failed').length;
    final interrupted = attempts
        .where((a) => a['status'] == 'interrupted')
        .length;
    final running = attempts.any((a) => a['status'] == 'running');
    final demo = row['provider'] == 'fixture/local';
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      title: Text(
        [
          roleLabel(row['kind']),
          if (demo) '演示',
          if (running) '进行中',
        ].join(' · '),
      ),
      subtitle: Text(
        [
          time,
          if (attempts.isEmpty)
            row['hasResult'] == 1 ? '复用结果' : '未调用'
          else
            '${attempts.length} 次尝试',
          if (failed > 0) '失败 $failed 次',
          if (interrupted > 0) '中断 $interrupted 次',
        ].join('  ·  '),
      ),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => showModelHistory(
        context,
        widget.gateway,
        work: work,
        bindingId: row['id'],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 24),
    title: const Text('模型调用记录'),
    content: SizedBox(
      width: 590,
      height: 530,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.work != null)
            Wrap(
              spacing: 8,
              children: [
                for (final key in [widget.work, null])
                  ChoiceChip(
                    label: Text(
                      key == null ? '未关联作品的资料' : widget.title ?? key,
                      overflow: TextOverflow.ellipsis,
                    ),
                    selected: work == key,
                    onSelected: loading
                        ? null
                        : (_) {
                            if (work != key) {
                              work = key;
                              _load();
                            }
                          },
                  ),
              ],
            ),
          if (loading) const LinearProgressIndicator(),
          if (error != null) Text(error!),
          Expanded(
            child: ListView(
              key: ValueKey(work),
              children: [
                if (!loading && records.isEmpty && error == null)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 24),
                    child: Text('还没有调用记录。升级前的任务可在原任务或提案中查看，缺失的参数会标为历史未知。'),
                  ),
                for (final record in records) _record(record),
                if (cursor != null)
                  TextButton(
                    onPressed: loading ? null : () => _load(more: true),
                    child: const Text('加载更早记录'),
                  ),
              ],
            ),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(onPressed: loading ? null : _load, child: const Text('刷新记录')),
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('关闭'),
      ),
    ],
  );
}
