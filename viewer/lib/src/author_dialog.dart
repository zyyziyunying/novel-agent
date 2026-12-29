import 'package:flutter/material.dart';
import 'package:novel_contracts/novel_contracts.dart';

import 'controller.dart';
import 'gateway.dart';
import 'library_gateway.dart';

Future<void> showAuthor(
  BuildContext context,
  WorkspaceController controller,
  Chapter chapter,
  TextSelection selection,
) => showDialog<void>(
  context: context,
  builder: (_) => _AuthorDialog(controller, chapter, selection),
);

class _AuthorDialog extends StatefulWidget {
  const _AuthorDialog(this.controller, this.chapter, this.selection);
  final WorkspaceController controller;
  final Chapter chapter;
  final TextSelection selection;
  @override
  State<_AuthorDialog> createState() => _AuthorState();
}

class _AuthorState extends State<_AuthorDialog> {
  final instruction = TextEditingController();
  late final WorkDetails details = widget.controller.details!;
  ScopedGateway get api => details.gateway;
  Json? data;
  String? error;
  bool busy = false;
  @override
  void initState() {
    super.initState();
    refresh();
  }

  @override
  void dispose() {
    instruction.dispose();
    super.dispose();
  }

  Future<void> refresh({Future<void> Function()? action}) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      if (action != null) await action();
      if (!mounted) return;
      final view = await api.authorView(details.work);
      if (!mounted) return;
      if (view['revision'] != widget.controller.workspace!.revision) {
        await widget.controller.load();
      }
      data = view;
    } on GatewayFailure catch (e) {
      error = e.message;
    } on FormatException catch (e) {
      error = e.message;
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  void send(String op, [Json? goal, Json fields = const {}]) {
    final text = instruction.text.trim();
    if (['start', 'add', 'correct'].contains(op) && text.isEmpty) {
      setState(() => error = '请先填写目标或补充说明。');
      return;
    }
    refresh(
      action: () async {
        final q = AuthorRequest.fromJson({
          'op': op,
          'work': details.work,
          'revision': data!['revision'],
          'id': api.nextModelRequest(),
          if (op == 'start') ...{
            'chapter': widget.chapter.id,
            'version': widget.chapter.head,
            'start': widget.selection.start,
            'end': widget.selection.end,
          },
          if (['start', 'add', 'correct'].contains(op)) 'text': text,
          if (goal != null) ...{'root': goal['id'], 'control': goal['control']},
          ...fields,
        });
        await api.submitAuthor(q);
        if (mounted && q.data['text'] == instruction.text.trim()) {
          instruction.clear();
        }
      },
    );
  }

  void decide(String proposal, bool accept) => refresh(
    action: () async {
      final c = widget.controller;
      if (c.workspace!.revision != data!['revision']) {
        throw const GatewayFailure('请刷新核对正文后再决定。');
      }
      if (!await c.act(accept ? 'acceptProposal' : 'rejectProposal', {
        'proposalId': proposal,
      })) {
        throw GatewayFailure(c.error ?? '请核对未决请求。');
      }
    },
  );

  Widget button(String label, VoidCallback action, {bool primary = false}) {
    final cb = busy || api.pendingAuthor != null ? null : action;
    return primary
        ? FilledButton.tonal(onPressed: cb, child: Text(label))
        : TextButton(onPressed: cb, child: Text(label));
  }

  Widget draft(Json g, Json d, int i, bool available) {
    final valid = d['valid'] == true;
    final String before = g['selection']['text'];
    final change = TextChange.between(before, d['fragment'] ?? before);
    final String? id = d['proposal'];
    return Card.outlined(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '稿 ${String.fromCharCode(65 + i)} · ${d["origin"] ?? "来源待核对"}',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            SelectableText(
              d['fragment'] ?? '无法读取',
              style: Theme.of(context).textTheme.bodyLarge,
            ),
            if (d['fragment'] != null)
              Text(
                '选段内差异 · ${change.start}–${change.end}  「${before.substring(change.start, change.end)}」→「${change.replacement}」',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            Text(switch (d['status']) {
              'accepted' => '已接受',
              'rejected' => '已拒绝',
              _ when !valid => '依据已变化，请重新查证。',
              'pending' => '待审 · $id',
              _ => '仅工作稿',
            }),
            if (d['attempt'] != null)
              ExpansionTile(
                title: const Text('来源与尝试'),
                children: [
                  SelectableText(
                    '原稿 r${d["revision"]} · 目标 ${d["target"]} · 授权 ${d["permission"]}\n${d["attempt"]}',
                  ),
                  for (final h in d['sources'])
                    Text(
                      '第${h["chapter"]}章 · ${h["version"]} [${h["start"]}, ${h["end"]})',
                    ),
                ],
              ),
            Wrap(
              children: [
                if (id == null && valid && available)
                  button(
                    '登记待审',
                    () => send('register', g, {
                      'round': g['round'],
                      'draft': d['id'],
                    }),
                    primary: true,
                  ),
                if (d['status'] == 'pending') ...[
                  if (valid)
                    button('接受正文', () => decide(id!, true), primary: true),
                  button('拒绝提案', () => decide(id!, false)),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget group(Json g) {
    final List drafts = g['drafts'];
    final active = g['state'] == 'active';
    final picked = drafts.any((d) => d['round'] == g['round']);
    final enabled = data!['enabled'] == true;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Divider(height: 30),
        Text(
          '目标 ${g["target"]} · ${g["goal"]}',
          style: Theme.of(context).textTheme.titleMedium,
        ),
        Text('原句 · ${g["selection"]["text"]}'),
        if (!active) Text(g['state'] == 'stop' ? '已停止' : '授权已收回'),
        for (final a in g['sessions'])
          ExpansionTile(
            title: Text(switch (a['state']) {
              'running' => '正在处理',
              'done' => '已交稿',
              'waiting' => '缺少依据，请补充',
              'failed' => '生成失败',
              'stale' => '依据已变更',
              'interrupted' => '中断，需核对用量',
              'superseded' => '已由新尝试替代',
              _ => '已取消',
            }),
            subtitle: a['log'] == null
                ? null
                : Text(
                    '模拟派发 ${a["log"]["attempts"].length} 次 · 已知 ${a["log"]["known"]} · 未知 ${a["log"]["unknown"]} 笔',
                  ),
            children: [
              if (a['log'] != null) ...[
                for (final op in a['log']['actions'])
                  Text(
                    const {
                          'skill': '加载方法',
                          'read': '查阅原文',
                          'wait': '等待报告',
                          'spawn': '委派',
                          'selection': '读取选段',
                        }[op] ??
                        op,
                  ),
                for (final msg in a['log']['observations']) Text(msg),
                for (final call in a['log']['attempts'])
                  Text('${call["role"]} · ${call["id"]}'),
              ],
              if (active && !['cancelled', 'superseded'].contains(a['state']))
                Wrap(
                  children: [
                    button(
                      '取消此分支',
                      () => send('cancel', g, {'session': a['id']}),
                    ),
                    if (enabled)
                      button(
                        '替换此尝试',
                        () => send('retry', g, {'session': a['id']}),
                      ),
                  ],
                ),
            ],
          ),
        for (final (i, d) in drafts.indexed) draft(g, d, i, !picked && enabled),
        if (active)
          Wrap(
            children: [
              if (enabled) ...[
                button('补充并另拟', () => send('add', g)),
                button('更正目标', () => send('correct', g)),
                if (picked) button('撤回选择并重选', () => send('reselect', g)),
              ],
              button('停止目标', () => send('stop', g)),
              button('收回授权', () => send('revoke', g)),
            ],
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final enabled = data?['enabled'] == true;
    final s = widget.selection;
    final selected =
        s.isValid && !s.isCollapsed && s.end <= widget.chapter.body.length;
    final pending = api.pendingAuthor;
    return Dialog(
      insetPadding: const EdgeInsets.all(12),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 640, maxHeight: 780),
        child: Column(
          children: [
            ListTile(
              title: const Text('主创工作稿 · 合成演示'),
              trailing: IconButton(
                tooltip: '关闭',
                onPressed: () => Navigator.pop(context),
                icon: const Icon(Icons.close),
              ),
            ),
            if (busy) const LinearProgressIndicator(),
            if (error != null)
              Padding(
                padding: const EdgeInsets.all(8),
                child: Text(
                  error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
                children: [
                  Wrap(
                    children: [
                      TextButton(
                        onPressed: busy ? null : () => refresh(),
                        child: const Text('刷新记录'),
                      ),
                      if (data != null)
                        button(
                          enabled ? '关闭原型' : '开启原型',
                          () => send(enabled ? 'disable' : 'enable', null, {
                            'epoch': data!['epoch'],
                          }),
                        ),
                      if (pending?.work == details.work)
                        TextButton(
                          onPressed: busy
                              ? null
                              : () => refresh(
                                  action: () => api.submitAuthor(pending!),
                                ),
                          child: const Text('原号重试'),
                        ),
                    ],
                  ),
                  if (enabled) ...[
                    Text(
                      selected
                          ? '当前选段 · ${widget.chapter.body.substring(s.start, s.end)}'
                          : '回到正文选中已保存的句子后，可发起新目标。',
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: instruction,
                      maxLength: 1024,
                      minLines: 1,
                      maxLines: 3,
                      decoration: const InputDecoration(
                        labelText: '目标或补充',
                        hintText: '例如：查证伏笔，写两版',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    if (selected)
                      button('生成工作稿', () => send('start'), primary: true),
                  ] else if (data != null)
                    const Text('已停止新任务与登记。历史和待审提案仍可核对。'),
                  if (data != null)
                    for (final g in data!['goals'])
                      if (g['selection']['chapter'] == widget.chapter.id)
                        group(g),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
