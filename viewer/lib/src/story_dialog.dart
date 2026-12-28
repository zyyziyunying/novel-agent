import 'package:flutter/material.dart';
import 'package:novel_contracts/novel_contracts.dart';

import 'controller.dart';
import 'gateway.dart';

class StoryDialog extends StatefulWidget {
  const StoryDialog({
    super.key,
    required this.controller,
    required this.number,
  });
  final WorkspaceController controller;
  final int number;
  @override
  State<StoryDialog> createState() => _StoryDialogState();
}

class _StoryDialogState extends State<StoryDialog> {
  WorkspaceController get owner => widget.controller;
  late int number = widget.number;
  String? historical;
  ChapterPlan? draft;
  late Future<Json> page = _read();
  bool writing = false;
  String? error;
  int tab = 0;
  Future<Json> _read() {
    final d = owner.details!;
    return d.gateway.story(d.work, number, node: historical);
  }

  void _refresh({int? at, String? node}) {
    setState(() {
      number = at ?? number;
      historical = node;
      page = _read();
    });
  }

  Future<void> _submit(Json data, String operation, Json payload) async {
    if (writing) return;
    setState(() {
      writing = true;
      error = null;
    });
    final failure = await owner.submitStory!(
      operation,
      payload,
      data['revision'],
    );
    if (!mounted) return;
    if (failure != null) await owner.load();
    if (!mounted) return;
    writing = false;
    error = failure;
    if (operation == 'savePlan') {
      draft = failure == null ? null : ChapterPlan.fromJson(payload);
      tab = 0;
      if (failure == null) number = payload['first'];
    }
    _refresh();
  }

  Future<void> _edit(Json data, [ChapterPlan? plan]) async {
    final result = await showDialog<Json>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _PlanForm(
        plan: plan,
        number: number,
        plans: items(
          data['plans'],
          (r) => ChapterPlan.fromJson((r as Json)['plan']),
        ),
      ),
    );
    if (result != null && mounted) await _submit(data, 'savePlan', result);
  }

  Future<void> _quote(
    String chapter,
    String version,
    ChapterEvidence evidence,
  ) async {
    final d = owner.details!;
    try {
      final text = await d.gateway.chapter(d.work, chapter, version);
      evidence.verify(text);
      if (!mounted) return;
      final left = String.fromCharCodes(
        text
            .substring(0, evidence.start)
            .runes
            .toList()
            .reversed
            .take(100)
            .toList()
            .reversed,
      );
      final right = String.fromCharCodes(
        text.substring(evidence.end).runes.take(100),
      );
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('原文证据'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '$chapter · $version · [${evidence.start}, ${evidence.end})',
                ),
                const SizedBox(height: 12),
                SelectableText.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: '${left.length < evidence.start ? '…' : ''}$left',
                      ),
                      TextSpan(
                        text: evidence.text,
                        style: TextStyle(
                          backgroundColor: Theme.of(
                            context,
                          ).colorScheme.primaryContainer,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      TextSpan(
                        text:
                            '$right${right.length < text.length - evidence.end ? '…' : ''}',
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('关闭'),
            ),
          ],
        ),
      );
    } catch (_) {
      if (mounted) setState(() => error = '原文版本不可用或证据不匹配。');
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    insetPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 24),
    title: const Text('剧情规划与记忆'),
    content: SizedBox(
      width: 720,
      height: 610,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (writing) const LinearProgressIndicator(),
          if (error != null)
            Text(
              error!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          Expanded(
            child: FutureBuilder<Json>(
              future: page,
              builder: (context, snapshot) {
                if (snapshot.connectionState != ConnectionState.done) {
                  return const Center(child: CircularProgressIndicator());
                }
                if (snapshot.hasError) {
                  return Center(
                    child: Text(
                      snapshot.error is GatewayFailure
                          ? (snapshot.error as GatewayFailure).message
                          : '剧情数据不可用，请刷新。',
                    ),
                  );
                }
                return _body(snapshot.data!);
              },
            ),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: writing
            ? null
            : () async {
                await owner.load();
                if (mounted) _refresh();
              },
        child: const Text('刷新'),
      ),
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('关闭'),
      ),
    ],
  );

  Widget _body(Json data) {
    final chapters = owner.workspace!.chapters;
    final plans = items(data['plans'], (v) => v as Json);
    final positions = <int>{
      number,
      chapters.length + 1,
      for (final c in chapters) c.number,
      for (final p in plans) ...[
        p['plan']['first'] as int,
        p['plan']['last'] as int,
      ],
    }.toList()..sort();
    final node = data['node'] == null
        ? null
        : ChapterNode.fromJson(data['node']);
    final old = historical != null;
    final active = plans
        .where((p) => ChapterPlan.fromJson(p['plan']).covers(number))
        .toList();
    return ListView(
      key: ValueKey((tab, number, historical)),
      children: [
        DropdownButtonFormField<int>(
          initialValue: number,
          isExpanded: true,
          decoration: const InputDecoration(labelText: '查看章节'),
          items: [
            for (final n in positions)
              DropdownMenuItem(
                value: n,
                child: Text(
                  '第 $n 章 · ${n <= chapters.length ? chapters[n - 1].title : "未写"}',
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
          onChanged: writing
              ? null
              : (v) {
                  if (v != null) _refresh(at: v);
                },
        ),
        const SizedBox(height: 8),
        Text(
          '已补建 ${data['covered']} / ${chapters.length} 章${switch (data['status']) {
            'interrupted' => ' · 上次中断，可继续',
            'failed' => ' · 上次失败，可重试',
            'running' => ' · 补建中',
            _ => '',
          }}',
        ),
        Wrap(
          spacing: 6,
          children: [
            for (final (i, name) in ['章节规划', '实际事件', '章末状态'].indexed)
              ChoiceChip(
                label: Text(name),
                selected: tab == i,
                onSelected: (_) => setState(() => tab = i),
              ),
          ],
        ),
        if ((data['history'] as List).isNotEmpty)
          DropdownButtonFormField<String>(
            initialValue: historical ?? '',
            isExpanded: true,
            decoration: const InputDecoration(labelText: '记忆来源'),
            items: [
              const DropdownMenuItem(value: '', child: Text('当前有效链')),
              for (final (i, h) in (data['history'] as List).indexed)
                DropdownMenuItem<String>(
                  value: h['node'],
                  child: Text(
                    '历史记录 ${i + 1} · ${h['version']}',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            onChanged: writing
                ? null
                : (v) => _refresh(node: v == '' ? null : v),
          ),
        if (old) const Text('历史记忆只读，规划采用状态显示当前选择。'),
        if (!old && number <= chapters.length)
          Wrap(
            children: [
              if (data['covered'] < chapters.length)
                TextButton(
                  onPressed: writing
                      ? null
                      : () => _submit(data, 'rebuildMemory', {}),
                  child: Text('从第 ${data['covered'] + 1} 章补建'),
                ),
              if (node != null)
                TextButton(
                  onPressed: writing ? null : () => _reextract(data),
                  child: const Text('从本章重新提取'),
                ),
            ],
          ),
        const Divider(),
        if (tab == 0) ...[
          if (!old)
            FilledButton.tonalIcon(
              onPressed: writing ? null : () => _edit(data),
              icon: const Icon(Icons.add),
              label: const Text('新建关键点'),
            ),
          if (draft != null && !old)
            TextButton(
              onPressed: writing ? null : () => _edit(data, draft),
              child: const Text('继续编辑未保存的规划'),
            ),
          if (active.isEmpty) const Text('本章尚无规划，可直接手写。'),
          for (final p in active) _plan(data, p, node),
          if (plans.length != active.length)
            ExpansionTile(
              title: const Text('其他章节与延后目标'),
              children: [
                for (final p in plans.where((p) => !active.contains(p)))
                  ListTile(
                    title: Text(p['plan']['title']),
                    subtitle: Text(
                      '第 ${p['plan']['first']} 章 · ${_status[p['status']]}',
                    ),
                    onTap: () => _refresh(at: p['plan']['first']),
                  ),
              ],
            ),
        ] else if (node == null)
          const Text('本章尚无有效记忆，规划不能作为已发生的事实。')
        else if (tab == 1) ...[
          if (node.events.isEmpty) const Text('已核对，本章没有新增事实。'),
          for (final (i, event) in node.events.indexed)
            _event(data, node, event, active, i),
        ] else ...[
          Text('截至第 $number 章末'),
          if ((data['state'] as List).isEmpty) const Text('当前没有有效事实。'),
          for (final v in data['state'])
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(
                '${v['observer'] ?? '客观'} · ${v['subject']} · ${v['property']}',
              ),
              subtitle: Text('${v['value']}\n依据第 ${v['number']} 章 · 查看原文'),
              onTap: () => _quote(
                v['chapterId'],
                v['versionId'],
                ChapterEvidence.fromJson(v['evidence']),
              ),
            ),
        ],
      ],
    );
  }

  Future<void> _reextract(Json data) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('重新提取记忆？'),
        content: const Text('本章及后续节点会重新提取。中断时可从缺口继续，原节点保留供回看。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('重新提取'),
          ),
        ],
      ),
    );
    if (confirm == true && mounted) {
      await _submit(data, 'reextractMemory', {'number': number});
    }
  }

  static const _status = {
    'candidate': '候选',
    'selected': '已选定',
    'replaced': '已取代',
    'archived': '已归档',
  };
  static const _progress = {
    'pending': '待核对',
    'complete': '已实现',
    'partial': '部分实现',
    'unmet': '未实现',
  };

  Widget _plan(Json data, Json row, ChapterNode? node) {
    final p = ChapterPlan.fromJson(row['plan']);
    final links = row['links'] as List;
    final bound = (data['bound'] as List).contains(p.version);
    final enabled = !writing && historical == null;
    return Card(
      child: ExpansionTile(
        key: ValueKey(p.version),
        title: Text(p.title),
        subtitle: Text(
          '${_status[row['status']]} · ${_progress[row['progress']]} · 第 ${p.first}–${p.last} 章${bound ? " · 成稿依据" : ""}',
        ),
        childrenPadding: const EdgeInsets.all(12),
        expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SelectableText('关键点 ${p.point}\n规划版本 ${p.version}'),
          if (p.actors.isNotEmpty) Text('涉及 ${p.actors.join("、")}'),
          if (p.requires.isNotEmpty) Text('前提 · ${p.requires}'),
          if (p.dependencies.isNotEmpty)
            Text('前置版本 · ${p.dependencies.join("、")}'),
          for (final (i, result) in p.outcomes.indexed) ...[
            const Divider(),
            Text(
              '预期 · $result',
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
            if (!links.any((l) => l['outcome'] == i))
              Text(row['reviewed'] == true ? '未实现' : '待核对'),
            for (final link in links.where((l) => l['outcome'] == i))
              if (node == null || link['node'] != node.basis.id)
                TextButton(
                  onPressed: () => _refresh(
                    at: link['number'],
                    node: historical == null ? null : link['node'],
                  ),
                  child: Text('查看第 ${link['number']} 章的依据'),
                )
              else
                TextButton(
                  onPressed: () => _quote(
                    node.basis.chapterId,
                    node.basis.versionId,
                    node.events[link['event']].evidence,
                  ),
                  child: Text(
                    '实际 · ${node.events[link['event']].value}（${link['reason'] == 'author' ? '作者确认' : '文字匹配'}）',
                  ),
                ),
            if (enabled && node != null && node.events.isNotEmpty)
              for (final (k, e) in node.events.indexed)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text('关联 · ${e.value}'),
                  value: links.any(
                    (l) =>
                        l['node'] == node.basis.id &&
                        l['event'] == k &&
                        l['outcome'] == i,
                  ),
                  onChanged: (v) => _submit(data, 'linkOutcome', {
                    'version': p.version,
                    'node': node.basis.id,
                    'event': k,
                    'outcome': i,
                    'linked': v!,
                  }),
                ),
          ],
          if (enabled)
            Wrap(
              children: [
                if (node != null &&
                    number == p.last &&
                    row['reviewed'] != true &&
                    row['progress'] != 'complete')
                  TextButton(
                    onPressed: () => _submit(data, 'reviewPlan', {
                      'version': p.version,
                      'node': node.basis.id,
                    }),
                    child: const Text('确认未关联目标未实现'),
                  ),
                if (row['status'] != 'selected')
                  TextButton(
                    onPressed: () =>
                        _submit(data, 'choosePlan', {'version': p.version}),
                    child: const Text('选用此版'),
                  ),
                TextButton(
                  onPressed: () => _edit(data, p),
                  child: const Text('调整或延后'),
                ),
                if (row['status'] != 'archived')
                  TextButton(
                    onPressed: () =>
                        _submit(data, 'archivePlan', {'version': p.version}),
                    child: const Text('归档'),
                  ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _event(
    Json data,
    ChapterNode node,
    Occurrence event,
    List<Json> plans,
    int i,
  ) {
    final names = [
      for (final p in plans)
        if ((p['links'] as List).any(
          (l) => l['node'] == node.basis.id && l['event'] == i,
        ))
          p['plan']['title'],
    ];
    return Card(
      child: ListTile(
        title: Text('${event.subject} · ${event.property} · ${event.value}'),
        trailing: historical == null && !writing && names.isEmpty
            ? IconButton(
                tooltip: '从本事件安排后续',
                icon: const Icon(Icons.post_add),
                onPressed: () => _edit(
                  data,
                  ChapterPlan.fromJson({
                    'point': 'event-${node.basis.id}-$i',
                    'version': 'origin',
                    'title': event.subject,
                    'actors': event.actors,
                    'first': number + 1,
                    'last': number + 1,
                    'requires': '第 $number 章 · ${event.evidence.text}',
                    'outcomes': [event.value],
                    'dependencies': [],
                  }),
                ),
              )
            : null,
        subtitle: Text(
          '${names.isEmpty ? "计划外或尚未关联" : names.join("、")}\n${event.observer ?? "客观"} · ${event.operation == "remove" ? "失效" : "记录"}\n“${event.evidence.text}”\n查看原文证据',
        ),
        onTap: () =>
            _quote(node.basis.chapterId, node.basis.versionId, event.evidence),
      ),
    );
  }
}

class _PlanForm extends StatefulWidget {
  const _PlanForm({required this.number, required this.plans, this.plan});
  final int number;
  final ChapterPlan? plan;
  final List<ChapterPlan> plans;
  @override
  State<_PlanForm> createState() => _PlanFormState();
}

class _PlanFormState extends State<_PlanForm> {
  late final title = TextEditingController(text: widget.plan?.title);
  late final actors = TextEditingController(
    text: widget.plan?.actors.join('、'),
  );
  late final first = TextEditingController(
    text: '${widget.plan?.first ?? widget.number}',
  );
  late final last = TextEditingController(
    text: widget.plan == null || widget.plan!.first == widget.plan!.last
        ? ''
        : '${widget.plan!.last}',
  );
  late final requires = TextEditingController(text: widget.plan?.requires);
  late final outcomes = TextEditingController(
    text: widget.plan?.outcomes.join('\n'),
  );
  late final deps = {...?widget.plan?.dependencies};
  String? error;
  @override
  void dispose() {
    for (final c in [title, actors, first, last, requires, outcomes]) {
      c.dispose();
    }
    super.dispose();
  }

  void _save() {
    final id = DateTime.now().microsecondsSinceEpoch;
    List<String> parts(String v, Pattern separator) => v
        .split(separator)
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    try {
      final p = ChapterPlan.fromJson({
        'point': widget.plan?.point ?? 'point-$id',
        'version': 'plan-$id',
        'title': title.text,
        'actors': parts(actors.text, RegExp('[、,，]')),
        'first': int.parse(first.text),
        'last': int.parse(last.text.isEmpty ? first.text : last.text),
        'requires': requires.text,
        'outcomes': parts(outcomes.text, '\n'),
        'dependencies': deps.toList(),
      });
      Navigator.pop(context, p.toJson());
    } on FormatException {
      setState(() => error = '请填写关键点和预期结果，检查章号、范围和重复项。');
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.plan == null ? '新建关键点' : '保存为新规划版本'),
    content: SizedBox(
      width: 500,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final (c, label) in [
              (title, '关键点'),
              (actors, '人物或物件（用顿号分隔）'),
              (first, '目标章号'),
              (last, '结束章号（单章可留空）'),
              (requires, '前置条件'),
              (outcomes, '预期结果（每行一项）'),
            ])
              TextField(
                controller: c,
                key: ValueKey(label),
                decoration: InputDecoration(labelText: label),
                maxLines: c == outcomes ? 4 : 1,
              ),
            if (widget.plans.any((p) => p.point != widget.plan?.point))
              ExpansionTile(
                title: const Text('前置规划版本'),
                children: [
                  for (final p in widget.plans.where(
                    (p) => p.point != widget.plan?.point,
                  ))
                    CheckboxListTile(
                      title: Text(p.title),
                      subtitle: Text(p.version),
                      value: deps.contains(p.version),
                      onChanged: (v) => setState(() {
                        if (v!) {
                          deps.add(p.version);
                        } else {
                          deps.remove(p.version);
                        }
                      }),
                    ),
                ],
              ),
            if (error != null)
              Text(
                error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(onPressed: _save, child: const Text('保存候选')),
    ],
  );
}
