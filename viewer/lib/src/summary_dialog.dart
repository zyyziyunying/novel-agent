import 'package:flutter/material.dart';
import 'package:novel_contracts/novel_contracts.dart';

import 'controller.dart';
import 'gateway.dart';
import 'model_controls.dart';
import 'model_history_dialog.dart';

Future<bool> previewIntro(BuildContext context, String title, String text) =>
    showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(child: SelectableText(text)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('拒绝'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('接受简介'),
          ),
        ],
      ),
    ).then((v) => v == true);

class SummaryDialog extends StatefulWidget {
  const SummaryDialog({
    super.key,
    required this.controller,
    required this.number,
  });
  final WorkspaceController controller;
  final int number;
  @override
  State<SummaryDialog> createState() => _SummaryDialogState();
}

class _SummaryDialogState extends State<SummaryDialog> {
  late final details = widget.controller.details!;
  Map<String, SummaryScope> index = {};
  Json? page;
  GenerationSettings? summarySettings, blurbSettings;
  String? blurbBinding, blurbProduct;
  String? selected, text, error, busy;
  late bool limited =
      widget.number < widget.controller.workspace!.chapters.length;
  int? get until => limited ? widget.number : null;
  @override
  void initState() {
    super.initState();
    _run(_load);
  }

  Future<void> _load() async {
    final result = await details.gateway.summaries(details.work, until);
    final nodes = SummaryScope.parse(result);
    if (!mounted) return;
    page = result;
    index = nodes;
    if (!nodes.containsKey(selected)) selected = result['root'];
    text = null;
  }

  Future<void> _run(Future<void> Function() task) async {
    if (busy != null) return;
    setState(() {
      busy = '正在读取';
      error = null;
    });
    try {
      await task();
    } catch (e) {
      error = e is GatewayFailure ? e.message : '摘要数据不可用，请刷新。';
      try {
        if (mounted) await _load();
      } catch (_) {
        page = null;
        index = {};
      }
    } finally {
      if (mounted) setState(() => busy = null);
    }
  }

  String _label(SummaryScope s) {
    final kind = const {
      'chapter': '章节',
      'range': '区间',
      'volume': '分卷',
      'book': '作品',
    }[s.kind];
    return '$kind摘要 · 第 ${s.first}${s.first == s.last ? "" : "–${s.last}"} 章';
  }

  String _status(SummaryScope s) =>
      const {'ready': '有效', 'missing': '未生成', 'stale': '已过期'}[s.status]!;

  Iterable<SummaryScope> _pending(SummaryScope s) sync* {
    if (s.ready) return;
    for (final id in s.inputs) {
      yield* _pending(index[id]!);
    }
    yield s;
  }

  Future<String> _read(
    String source, {
    String kind = 'summary',
    bool cachedOnly = false,
    bool recompute = false,
  }) async {
    final result = await details.gateway.deriveResult(
      {'work': details.work, 'kind': kind, 'source': source, 'until': until},
      settings: cachedOnly
          ? null
          : kind == 'summary'
          ? summarySettings
          : blurbSettings,
      cachedOnly: cachedOnly,
      recompute: recompute,
    );
    if (kind == 'blurb') {
      blurbSettings = null;
      blurbBinding = result['bindingId'];
      blurbProduct = result['summaryProduct'];
    }
    return result['text'];
  }

  Future<void> _redo(SummaryScope scope) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('重新生成这份摘要？'),
        content: Text(
          '${_label(scope)}将调用一次模型。成功后切换到新摘要，依赖原摘要的上级摘要需更新。旧结果和已保存简介会保留。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('确认重算'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    await _run(() async {
      final result = await _read(scope.source, recompute: true);
      summarySettings = null;
      if (!mounted) return;
      await _load();
      if (selected == scope.source) text = result;
    });
  }

  Future<void> _generate(
    SummaryScope target,
    List<SummaryScope> pending,
  ) async {
    String? result;
    for (final (i, s) in pending.indexed) {
      if (!mounted) return;
      setState(() => busy = '补建 ${i + 1}/${pending.length} · ${_label(s)}');
      result = await _read(s.source);
    }
    if (!mounted) return;
    if (result == null) {
      result = await _read(target.source, cachedOnly: true);
    } else {
      summarySettings = null;
      await _load();
    }
    if (selected == target.source) text = result;
  }

  Future<void> _blurb(SummaryScope s) async {
    final candidate = await _read(s.source, kind: 'blurb');
    if (!mounted ||
        !await previewIntro(context, '作品简介候选', candidate) ||
        !mounted) {
      return;
    }
    final failure = await widget.controller.submitStory!('saveBlurb', {
      'source': s.source,
      'text': candidate,
      'summaryProduct': ?blurbProduct,
    }, page!['revision']);
    if (failure != null) throw GatewayFailure(failure);
    await _load();
  }

  Future<void> _original(SummaryScope s) async {
    final body = await details.gateway.chapter(
      details.work,
      s.chapter!,
      s.version!,
    );
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('第 ${s.first} 章 · ${s.version}'),
        content: SingleChildScrollView(child: SelectableText(body)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('返回'),
          ),
        ],
      ),
    );
  }

  void _select(String? id) => setState(() {
    selected = id;
    blurbSettings = summarySettings = null;
    text = null;
    error = null;
  });

  @override
  Widget build(BuildContext context) {
    final s = index[selected];
    final pending = s == null ? <SummaryScope>[] : _pending(s).toList();
    final enabled = busy == null;
    final blurb = page?['blurb'];
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 24),
      title: const Text('分层摘要与作品简介'),
      content: SizedBox(
        width: 660,
        height: 550,
        child: ListView(
          children: [
            if (busy != null) Text(busy!),
            if (error != null)
              Text(
                error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text('只看截至第 ${widget.number} 章的进展'),
              value: limited,
              onChanged: !enabled
                  ? null
                  : (v) => _run(() async {
                      limited = v;
                      blurbSettings = summarySettings = null;
                      selected = null;
                      await _load();
                    }),
            ),
            if (page != null && s == null) const Text('当前范围尚无已保存的非空正文。'),
            if (s != null) ...[
              DropdownButtonFormField<String>(
                key: ValueKey(s.source),
                initialValue: s.source,
                isExpanded: true,
                decoration: const InputDecoration(labelText: '已保存正文范围'),
                items: [
                  for (final v in index.values.toList().reversed)
                    DropdownMenuItem(
                      value: v.source,
                      child: Text(
                        '${_label(v)} · ${_status(v)}',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                onChanged: enabled ? _select : null,
              ),
              const SizedBox(height: 12),
              if (pending.isNotEmpty)
                ExpansionTile(
                  title: Text('待补建 ${pending.length} 项'),
                  children: [
                    for (final v in pending)
                      Text('${_label(v)} · ${_status(v)}'),
                  ],
                ),
              ModelOptions(
                gateway: details.gateway,
                work: details.work,
                kind: 'summary',
                enabled: enabled,
                value: summarySettings,
                label: '摘要参数预览',
                note: s.ready
                    ? '查看有效摘要不会调用模型。显式重算会调用一次。'
                    : '当前范围待补建 ${pending.length} 项，命中已有结果时跳过调用。',
                onChanged: (v) => setState(() => summarySettings = v),
              ),
              FilledButton.tonal(
                onPressed: enabled
                    ? () => _run(() => _generate(s, pending))
                    : null,
                child: Text(s.ready ? '查看有效摘要' : '按需补建 ${pending.length} 项'),
              ),
              if (s.ready)
                Wrap(
                  children: [
                    TextButton(
                      onPressed: enabled
                          ? () => showModelHistory(
                              context,
                              details.gateway,
                              work: details.work,
                              bindingId:
                                  page?['origins']?[s.source]?['binding'],
                            )
                          : null,
                      child: const Text('摘要生成来源'),
                    ),
                    TextButton(
                      onPressed: enabled ? () => _redo(s) : null,
                      child: const Text('用当前参数重算'),
                    ),
                  ],
                ),
              if (text != null)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: SelectableText(text!),
                ),
              const Divider(),
              Text('来源 · ${s.rule}'),
              if (s.chapter != null)
                TextButton(
                  onPressed: enabled ? () => _run(() => _original(s)) : null,
                  child: Text('查看原文 · ${s.version}'),
                ),
              for (final id in s.inputs)
                ListTile(
                  title: Text(_label(index[id]!)),
                  subtitle: Text(_status(index[id]!)),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: enabled ? () => _select(id) : null,
                ),
              if (!limited && s.kind == 'book') ...[
                const Divider(),
                if (blurb != null) ...[
                  Text(blurb['current'] ? '已接受的作品简介' : '作品简介 · 来源已变化，请核对'),
                  SelectableText(blurb['text']),
                ],
                ModelOptions(
                  gateway: details.gateway,
                  work: details.work,
                  kind: 'blurb',
                  enabled: enabled,
                  value: blurbSettings,
                  label: '作品简介参数预览',
                  onChanged: (v) => setState(() => blurbSettings = v),
                ),
                if (blurbBinding != null)
                  TextButton(
                    onPressed: () => showModelHistory(
                      context,
                      details.gateway,
                      work: details.work,
                      bindingId: blurbBinding,
                    ),
                    child: const Text('上次简介调用详情'),
                  ),
                TextButton(
                  onPressed: enabled && s.ready
                      ? () => _run(() => _blurb(s))
                      : null,
                  child: const Text('从有效作品摘要生成简介候选'),
                ),
              ],
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: enabled ? () => _run(_load) : null,
          child: const Text('刷新摘要'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('返回规划'),
        ),
      ],
    );
  }
}
