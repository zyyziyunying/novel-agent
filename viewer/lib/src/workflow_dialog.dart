import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'controller.dart';
import 'gateway.dart';
import 'impact_dialog.dart';

Future<void> showWorkflows(
  BuildContext context,
  WorkspaceController owner, {
  String? proposal,
  Json? selection,
}) => showDialog<void>(
  context: context,
  barrierDismissible: false,
  builder: (_) =>
      WorkflowDialog(owner: owner, proposal: proposal, selection: selection),
);

class WorkflowDialog extends StatefulWidget {
  const WorkflowDialog({
    super.key,
    required this.owner,
    this.proposal,
    this.selection,
  });
  final WorkspaceController owner;
  final String? proposal;
  final Json? selection;
  @override
  State<WorkflowDialog> createState() => _WorkflowDialogState();
}

class _WorkflowDialogState extends State<WorkflowDialog> {
  late final details = widget.owner.details!;
  late final int? initialRevision;
  late String kind = widget.proposal != null
      ? 'review'
      : widget.selection != null
      ? 'edit'
      : 'plan';
  TextEditingController get instruction =>
      kind == 'plan' ? planInstruction : draftInstruction;
  final planInstruction = TextEditingController(),
      draftInstruction = TextEditingController(),
      first = TextEditingController(),
      count = TextEditingController(text: '1'),
      viewpoint = TextEditingController(),
      withhold = TextEditingController();
  final roles = <String>{};
  Json? page;
  bool busy = false;
  String? error, progress;
  Timer? ticker;
  late final token = DateTime.now().microsecondsSinceEpoch;
  int serial = 0;
  Json? get task => page?['task'] == null ? null : page!['runs'].single;
  @override
  void initState() {
    super.initState();
    initialRevision = widget.owner.workspace?.revision;
    if (kind == 'review') roles.add('continuity');
    _run(() => _load());
  }

  @override
  void dispose() {
    ticker?.cancel();
    for (final c in [
      planInstruction,
      draftInstruction,
      first,
      count,
      viewpoint,
      withhold,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await action();
    } on GatewayFailure catch (e) {
      error = e.message;
    } on FormatException catch (e) {
      error = e.message;
    } on Object {
      error = '无法核对当前任务。请刷新进度，确认已有结果后再继续。';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _load([String? id]) async {
    final result = await details.gateway.workflows(details.work, task: id);
    if (!mounted) return;
    page = result;
    if (first.text.isEmpty) first.text = (result['count'] + 1).toString();
  }

  void _track(String id) {
    var reading = false;
    ticker = Timer.periodic(const Duration(seconds: 3), (timer) async {
      if (reading) return;
      reading = true;
      try {
        final summary = await details.gateway.workflows(details.work);
        final current = (summary['runs'] as List)
            .where((r) => r['id'] == id)
            .firstOrNull;
        if (mounted && timer.isActive && current != null) {
          setState(
            () => progress = [
              for (final s in current['steps'])
                "${workflowRoles[s['role']]} · ${workflowStatuses[s['status']]}",
            ].join(' / '),
          );
        }
      } on Object {
        // The original POST and the durable task record remain authoritative.
      } finally {
        reading = false;
      }
    });
  }

  Future<void> _launch(String mode, {String? retry}) => _run(() async {
    if (mode == 'edit' && initialRevision != page!['revision']) {
      throw const GatewayFailure('选段对应的版本已经变化，请重新选择。');
    }
    if (mode == 'plan' &&
        (int.tryParse(first.text) == null ||
            int.tryParse(count.text) == null)) {
      throw const GatewayFailure('请填写起始章号和章数。');
    }
    if (!['review', 'memory', 'resume'].contains(mode) &&
        instruction.text.trim().isEmpty) {
      throw const GatewayFailure('请填写创作要求。');
    }
    final options = <String, dynamic>{
      if (mode == 'plan') ...{
        'first': int.parse(first.text),
        'count': int.parse(count.text),
      },
      if (mode == 'review') 'proposalId': widget.proposal,
      if (mode == 'edit') ...widget.selection!,
      if (['write', 'edit', 'review'].contains(mode)) 'reviews': roles.toList(),
      if (['write', 'edit'].contains(mode)) ...{
        if (viewpoint.text.trim().isNotEmpty)
          'viewpoint': viewpoint.text.trim(),
        if (withhold.text.trim().isNotEmpty) 'withhold': withhold.text.trim(),
      },
      if (['write', 'edit', 'plan'].contains(mode))
        'instruction': instruction.text.trim(),
    };
    final command = WorkflowRequest.fromJson({
      'work': details.work,
      'id': retry ?? 'creative-$token-${++serial}',
      'revision': page!['revision'],
      'kind': mode,
      'options': options,
    });
    _track(command.id);
    try {
      page = await details.gateway.workflows(
        details.work,
        task: command.id,
        command: command,
      );
    } on GatewayFailure catch (e) {
      try {
        await _load(command.id);
        error = e.message;
      } on Object {
        throw GatewayFailure('${e.message} 请先刷新任务列表核对进度。');
      }
    } finally {
      ticker?.cancel();
      progress = null;
    }
    if (mounted) {
      final host = widget.owner;
      if (!await host.load()) error = host.error;
    }
  });

  Future<void> _act(String op, Json payload) => _run(() async {
    final id = task!['id'];
    final failure = await widget.owner.submitStory!(
      op,
      payload,
      page!['revision'],
    );
    if (failure != null) {
      error = failure;
      await widget.owner.load();
    }
    await _load(id);
  });

  List<Widget> _form() {
    final works = page!['runs'] as List;
    final countDone = page!['covered'], total = page!['count'];
    final owner = widget.owner;
    final blocked =
        (owner.details?.blockers ?? []).isNotEmpty ||
        countDone < total ||
        (owner.workspace?.chapters.any(
              (c) => c.needsReview || owner.isEmpty(c),
            ) ??
            false);
    return [
      if (widget.proposal == null && widget.selection == null)
        Wrap(
          spacing: 6,
          children: [
            for (final k in ['plan', 'write', 'memory'])
              ChoiceChip(
                label: Text(workflowKinds[k]!),
                selected: k == kind,
                onSelected: (_) => setState(() {
                  kind = k;
                  error = null;
                }),
              ),
          ],
        )
      else
        Text(
          kind == 'edit'
              ? '仅替换选中范围，审查只读候选。'
              : '候选 ${widget.proposal} · 审查不会改写原文。',
        ),
      const SizedBox(height: 12),
      if (kind == 'plan') ...[
        const Text('只保存候选，选用后才会用于起草。'),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: first,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(labelText: '起始章号'),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: TextField(
                controller: count,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(labelText: '章数（1–10）'),
              ),
            ),
          ],
        ),
      ],
      if (kind == 'write') ...[
        Text('将起草第 ${total + 1} 章，仅使用已选规划。'),
        for (final p in page!['nextPlans'] ?? []) Text("• ${p['title']}"),
      ],
      if (['plan', 'edit', 'write'].contains(kind))
        TextField(
          controller: instruction,
          minLines: 2,
          maxLines: 5,
          decoration: InputDecoration(
            labelText: '创作要求',
            hintText: kind == 'plan' ? '例如，第八章揭示师父假死' : '填写本次正文要求',
          ),
        ),
      if (kind == 'write' || kind == 'edit') ...[
        TextField(
          controller: viewpoint,
          decoration: const InputDecoration(labelText: '人物视角（可选）'),
        ),
        TextField(
          controller: withhold,
          decoration: const InputDecoration(labelText: '禁止揭示的词（可选）'),
        ),
      ],
      if (['edit', 'write', 'review'].contains(kind)) ...[
        const SizedBox(height: 12),
        Text(kind == 'review' ? '选择审查内容' : '生成后审查（可跳过）'),
        Wrap(
          spacing: 8,
          children: [
            for (final role in reviewRoles)
              FilterChip(
                label: Text(workflowRoles[role]!),
                selected: roles.contains(role),
                onSelected: (v) => setState(() {
                  if (v) {
                    roles.add(role);
                  } else {
                    roles.remove(role);
                  }
                }),
              ),
          ],
        ),
      ],
      if (kind == 'memory') Text('已覆盖 $countDone / $total 章。只处理已保存正文，从缺口继续。'),
      if (kind == 'write' && blocked) const Text('请先补齐记忆并处理空章、正文复查和本章前提。'),
      const SizedBox(height: 14),
      FilledButton(
        onPressed:
            kind == 'review' && roles.isEmpty ||
                kind == 'write' && blocked ||
                kind == 'memory' && countDone == total
            ? null
            : () => _launch(kind),
        child: Text(switch (kind) {
          'plan' => '生成候选规划',
          'memory' => '补建记忆并核对影响',
          'review' => '开始审查',
          _ => '生成正文提案',
        }),
      ),
      const Divider(height: 32),
      Text('本作品的创作任务', style: Theme.of(context).textTheme.titleMedium),
      if (works.isEmpty) const Text('暂无任务。完成的步骤可在这里回看。'),
      for (final t in works)
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: Text("${workflowKinds[t['kind']]} · r${t['revision']}"),
          subtitle: Text(
            [
              for (final s in t['steps'])
                "${workflowRoles[s['role']]} ${workflowStatuses[s['status']]}",
            ].join(' · '),
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => _run(() => _load(t['id'])),
        ),
    ];
  }

  Widget _jsonDetails(String label, Object data) => ExpansionTile(
    title: Text(label),
    children: [
      SelectableText(const JsonEncoder.withIndent('  ').convert(data)),
    ],
  );

  Widget _step(Json step) {
    final role = step['role'], status = step['status'], output = step['output'];
    final data = step['input']?['data'];
    final calls = items(step['calls'] ?? [], (c) => c as Json);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              "${workflowRoles[role]} · ${workflowStatuses[status]}",
              style: Theme.of(context).textTheme.titleSmall,
            ),
            Text(
              "尝试 ${step['attempts']} 次${step['input']?['units'] == null ? '' : ' · ${step['input']['units']} UTF-16'}",
            ),
            if (step['message'] != null)
              Text(
                step['message'],
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            if (role == 'plan' && output != null)
              for (final plan in output['plans'])
                ExpansionTile(
                  title: Text(plan['title']),
                  subtitle: Text("第 ${plan['first']} 章"),
                  expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text("前提 · ${plan['requires']}"),
                    for (final outcome in plan['outcomes']) Text('• $outcome'),
                    TextButton(
                      onPressed: () async {
                        final id = task!['id'];
                        await showImpact(
                          context,
                          widget.owner,
                          plan['first'],
                          trial: plan['version'],
                        );
                        if (mounted) await _run(() => _load(id));
                      },
                      child: const Text('试算影响'),
                    ),
                    if ((page!['selected'] ?? []).contains(plan['version']))
                      const Text('已选用')
                    else
                      TextButton(
                        onPressed: () =>
                            _act('choosePlan', {'version': plan['version']}),
                        child: const Text('选用此关键点'),
                      ),
                  ],
                ),
            if (reviewRoles.contains(role) && output != null) ...[
              if (output['notes'].isEmpty) const Text('本次未提出意见。'),
              for (final note in output['notes']) ...[
                SelectableText("「${note['quote']}」"),
                Text(note['note']),
                if (note['source'] != null)
                  _jsonDetails('核对依据', data['sources'][note['source']])
                else if (role == 'continuity')
                  const Text('未引用前文证据，需人工判断。'),
              ],
            ],
            if (role == 'memory')
              for (final c in step['chapters'])
                Text(
                  "第 ${c['number']} 章 · ${c['reused'] == 1
                      ? '回放'
                      : c['node'] == null
                      ? '未完成'
                      : '已提取'}",
                ),
            if (role == 'impact' && output != null) ...[
              Text("待复查 ${output['reviews'].length} 项 · 模型调用 0 次"),
              TextButton(
                onPressed: () =>
                    showImpact(context, widget.owner, page!['covered']),
                child: const Text('查看影响与复查'),
              ),
            ],
            if (role != 'impact') ...[
              Text('模型调用 ${calls.length} 次'),
              for (final c in calls)
                Text(
                  "${const {'generation': '生成', 'selection': '选材'}[c['purpose']] ?? workflowRoles[c['purpose']] ?? c['purpose']} · ${c['units']} UTF-16 · ${workflowStatuses[c['status']]} · ${c['usage'] == null ? '用量未知' : jsonEncode(c['usage'])}",
                ),
              if (calls.isNotEmpty) const Text('未提供的费用未知'),
            ],
            _jsonDetails('步骤输入、输出与用量', step),
          ],
        ),
      ),
    );
  }

  List<Widget> _details(Json t) {
    final canAccept =
        t['edit'] == true ||
        ((widget.owner.details?.blockers.isEmpty ?? true) &&
            page!['covered'] == page!['count'] &&
            !(widget.owner.workspace?.chapters.any(
                  (c) => c.needsReview || widget.owner.isEmpty(c),
                ) ??
                false));
    final steps = (t['steps'] as List).cast<Json>();
    final retry =
        steps.any(
          (s) => ['failed', 'interrupted', 'waiting'].contains(s['status']),
        ) &&
        steps.every((s) => !['running', 'stale'].contains(s['status']));
    return [
      Text(
        "${workflowKinds[t['kind']]} · ${t['provider']} · r${t['revision']}",
      ),
      if (t['request']['options']['instruction'] != null)
        Text(t['request']['options']['instruction']),
      if (retry && (t['decision'] == null || t['decision'] == 'pending'))
        FilledButton.tonal(
          onPressed: () => _launch('resume', retry: t['id']),
          child: const Text('仅继续未完成步骤'),
        ),
      if (steps.any((s) => s['status'] == 'stale'))
        const Text('来源已经变化。旧成果保留，请返回列表重新发起。'),
      if (t['candidate'] != null)
        ExpansionTile(
          title: const Text('查看正文候选'),
          children: [SelectableText(t['candidate'])],
        ),
      for (final step in steps) _step(step),
      if (t['decision'] == 'pending')
        Wrap(
          spacing: 8,
          children: [
            FilledButton(
              onPressed: canAccept
                  ? () => _act('acceptProposal', {'proposalId': t['proposal']})
                  : null,
              child: const Text('接受正文提案'),
            ),
            OutlinedButton(
              onPressed: () =>
                  _act('rejectProposal', {'proposalId': t['proposal']}),
              child: const Text('拒绝提案'),
            ),
          ],
        ),
      if (t['decision'] == 'rejected') const Text('已拒绝，正文与记忆不变。'),
      if (t['decision'] == 'accepted') ...[
        const Text('正文已保存。记忆进度独立记录。'),
        if (page!['count'] > page!['covered'])
          FilledButton.tonal(
            onPressed: () => _launch('memory'),
            child: const Text('补建记忆并核对影响'),
          ),
      ],
    ];
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 24),
    title: const Text('创作任务与进度'),
    content: SizedBox(
      width: 740,
      height: 620,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (busy) const LinearProgressIndicator(),
          if (progress != null)
            Text(progress!, maxLines: 3, overflow: TextOverflow.ellipsis),
          if (error != null)
            Flexible(
              child: SingleChildScrollView(
                child: Text(
                  error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            ),
          Expanded(
            child: AbsorbPointer(
              absorbing: busy,
              child: ListView(
                key: ValueKey((kind, page?['task'])),
                children: [
                  if (page != null)
                    ...(task == null ? _form() : _details(task!)),
                ],
              ),
            ),
          ),
        ],
      ),
    ),
    actions: [
      if (task != null)
        TextButton(
          onPressed: busy ? null : () => _run(() => _load()),
          child: const Text('任务列表'),
        ),
      TextButton(
        onPressed: busy
            ? null
            : () => _run(() async {
                await widget.owner.load();
                await _load(task?['id']);
              }),
        child: const Text('刷新'),
      ),
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('返回'),
      ),
    ],
  );
}
