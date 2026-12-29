import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'controller.dart';
import 'gateway.dart';
import 'impact_dialog.dart';
import 'library_gateway.dart';
import 'model_history_dialog.dart';
import 'model_preview_dialog.dart';

// Retained by the work controller across reconnects, never by selected UI tab.
final _uncertain = Expando<WorkflowRequest>();
final _tracking = Expando<String>();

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
  late final String work = widget.owner.details!.work;
  ScopedGateway get gateway => widget.owner.details!.gateway;
  WorkflowRequest? get pending => _uncertain[widget.owner];
  GenerationSettings? settings;
  bool stalePreview = false, pendingWasPreviewed = false;
  bool get active => task?['active'] == true;
  bool get offline => widget.owner.provider == '未配置模型';
  bool get fixture => widget.owner.provider.startsWith('fixture');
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
  bool busy = false, checkedList = false;
  String? error;
  Timer? ticker;
  late final token = DateTime.now().microsecondsSinceEpoch;
  int serial = 0;
  Json? get task => page?['task'] == null ? null : page!['runs'].single;
  @override
  void initState() {
    super.initState();
    initialRevision = widget.owner.workspace?.revision;
    if (kind == 'review') roles.add('continuity');
    final tracked = widget.proposal == null && widget.selection == null
        ? _tracking[widget.owner]
        : null;
    _run(() => _load(pending?.id ?? tracked));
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
    ticker?.cancel();
    ticker = null;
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
      if (mounted) {
        setState(() => busy = false);
        if (active && error == null) _track(task!['id']);
      }
    }
  }

  Future<void> _load([String? id]) async {
    final connection = gateway;
    final result = await connection.workflows(work, task: id);
    if (!mounted || connection != gateway) return;
    final recovery =
        id != null && (pending?.id == id || _tracking[widget.owner] == id);
    _showPage(result);
    if (recovery) await _refreshOwner();
  }

  void _showPage(Json result) {
    page = result;
    checkedList = pending != null && result['task'] == null;
    if (active) {
      _tracking[widget.owner] = result['task'];
    } else if (result['task'] == null ||
        _tracking[widget.owner] == result['task']) {
      _tracking[widget.owner] = null;
    }
    if (pending != null && pending!.id == result['task']) {
      _uncertain[widget.owner] = null;
      if (pendingWasPreviewed) {
        settings = null;
        pendingWasPreviewed = false;
      }
    }
    if (first.text.isEmpty) first.text = (result['count'] + 1).toString();
  }

  Future<void> _refreshOwner() async {
    final host = widget.owner;
    if (!active && !await host.load() && mounted) error = host.error;
  }

  void _track(String id) {
    // One GET at a time. Returning to the list or refreshing manually
    // invalidates the timer and any in-flight response from it.
    ticker = Timer(const Duration(seconds: 2), () async {
      final reading = ticker;
      final connection = gateway;
      bool current() =>
          mounted &&
          ticker == reading &&
          !busy &&
          task?['id'] == id &&
          gateway == connection;
      try {
        final result = await connection.workflows(work, task: id);
        if (!current()) return;
        setState(() => _showPage(result));
        if (active) {
          _track(id);
        } else {
          await _refreshOwner();
          if (current()) setState(() {});
        }
      } on Object {
        if (current()) {
          setState(() => error = '暂时无法读取进度。任务可能仍在执行，请重连后按原编号刷新。');
        }
      }
    });
  }

  Future<void> _preview() async {
    final mode = kind;
    final connection = gateway;
    final value = await showModelPreview(
      context,
      connection,
      kind: mode,
      work: work,
      title: widget.owner.workspace?.title,
      reviews: ['write', 'edit', 'review'].contains(mode)
          ? roles.toList()
          : const [],
      note: mode == 'memory'
          ? "待处理 ${page!['count'] - page!['covered']} 章，已覆盖的章节不会重提。"
          : null,
      initial: settings,
    );
    if (mounted && value != null && kind == mode && gateway == connection) {
      setState(() {
        settings = value;
        stalePreview = false;
        error = null;
      });
    }
  }

  Future<void> _submit(WorkflowRequest command) async {
    final host = widget.owner;
    final connection = gateway;
    if (pending != null) throw const GatewayFailure('请先按原任务编号确认进度。');
    // Retain the exact identity even if the dialog closes before acceptance.
    checkedList = false;
    _uncertain[host] = command;
    pendingWasPreviewed =
        command.data['modelSettings'] != null &&
        command.data['previousTask'] == null;
    try {
      final result = await connection.workflows(
        work,
        task: command.id,
        command: command,
        asyncRequest: true,
      );
      if (!mounted || gateway != connection) return;
      _showPage(result);
    } on GatewayFailure catch (e) {
      if (!e.uncertain) {
        if (_uncertain[host] == command) _uncertain[host] = null;
        if (pendingWasPreviewed && e.code == 'preview_conflict') {
          stalePreview = true;
          throw const GatewayFailure('设置已更新。已保留本次调整，请重新预览后再提交。');
        }
        rethrow;
      }
      if (!mounted || gateway != connection) return;
      // A lost acknowledgement never authorizes another POST.
      await _load(command.id);
      return;
    }
    if (mounted) await _refreshOwner();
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
    await _submit(
      WorkflowRequest.fromJson({
        'work': work,
        'id': retry ?? 'creative-$token-${++serial}',
        'revision': page!['revision'],
        'kind': mode,
        'options': options,
        if (mode != 'resume' && mode == kind) 'modelSettings': ?settings?.data,
      }),
    );
  });

  Future<void> _fork(Json original, {bool review = false}) async {
    final q = WorkflowRequest.fromJson(original['request']);
    final mode = review ? 'review' : q.kind;
    final reviews = List<String>.from(q.options['reviews'] ?? []);
    if (review && reviews.isEmpty) reviews.add('continuity');
    final revision = page!['revision'];
    if (mode == 'edit' && q.revision != revision) {
      setState(() => error = '旧选段可能已变化，请返回正文重新选择范围。');
      return;
    }
    final connection = gateway;
    final value = await showModelPreview(
      context,
      connection,
      kind: mode,
      work: work,
      title: widget.owner.workspace?.title,
      reviews: reviews,
      note: review ? '只对同一份待处理提案重审，保留原任务及意见。' : '按当前作品版本另建任务，保留原任务及结果。',
    );
    if (!mounted || value == null || gateway != connection) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(review ? '重审原提案' : '换设置新建'),
        content: Text(
          review
              ? "本次仅生成${reviews.map((r) => workflowRoles[r]).join('、')}意见，会单独记录用量。"
              : "沿用原任务要求，依据当前作品版本 r$revision 重新执行“${workflowKinds[mode]}”，可能产生新的费用。",
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('新建并执行'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true || gateway != connection) return;
    await _run(
      () => _submit(
        WorkflowRequest.fromJson({
          'work': work,
          'id': 'creative-$token-${++serial}',
          'revision': revision,
          'kind': mode,
          'previousTask': q.id,
          'modelSettings': value.data,
          'options': review
              ? {'proposalId': original['proposal'], 'reviews': reviews}
              : q.options,
        }),
      ),
    );
  }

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
                  if (kind == k) return;
                  settings = null;
                  stalePreview = false;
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
                  settings = null;
                  stalePreview = false;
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
      OutlinedButton.icon(
        onPressed: kind == 'review' && roles.isEmpty ? null : _preview,
        icon: const Icon(Icons.tune),
        label: Text(settings == null ? '参数预览与临时调整' : '重新预览参数'),
      ),
      if (settings != null)
        Row(
          children: [
            Expanded(
              child: Text(
                stalePreview
                    ? '需要重新核对参数'
                    : "已预览 · 配置 r${settings!.data['configRevision']}${settings!.data.containsKey('temporary') ? ' · 仅本次调整' : ''}",
              ),
            ),
            IconButton(
              tooltip: '取消本次设置，恢复继承',
              icon: const Icon(Icons.close, size: 18),
              onPressed: () => setState(() {
                settings = null;
                stalePreview = false;
                error = null;
              }),
            ),
          ],
        ),
      if (kind == 'review' && roles.isEmpty) const Text('请至少选择一项审查。'),
      const SizedBox(height: 8),
      FilledButton(
        onPressed:
            offline ||
                pending != null ||
                stalePreview ||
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
          title: Text(
            "${workflowKinds[t['kind']]} · r${t['revision']}${t['active'] == true ? ' · 执行中' : ''}",
          ),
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
              Text('调用尝试 ${calls.length} 次'),
              for (final c in calls)
                Text(
                  "${const {'generation': '生成', 'selection': '选材'}[c['purpose']] ?? workflowRoles[c['purpose']] ?? c['purpose']} · ${c['units']} UTF-16 · ${workflowStatuses[c['status']]} · ${c['usage'] == null ? '用量未知' : '已记录用量'}",
                ),
              if (calls.isNotEmpty)
                Text(
                  task?['provider'] == 'fixture/local'
                      ? '演示生成，不计费'
                      : '无计价依据时费用未知',
                ),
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
        !active &&
        steps.any(
          (s) => ['failed', 'interrupted', 'waiting'].contains(s['status']),
        ) &&
        steps.every((s) => !['running', 'stale'].contains(s['status']));
    return [
      Text(
        "${workflowKinds[t['kind']]} · ${t['provider']} · r${t['revision']}",
      ),
      SelectableText(
        "任务编号 ${t['id']}",
        style: Theme.of(context).textTheme.bodySmall,
      ),
      if (t['request']['previousTask'] != null)
        TextButton(
          onPressed: () => _run(() => _load(t['request']['previousTask'])),
          child: Text("查看原任务 · ${t['request']['previousTask']}"),
        ),
      if (t['request']['options']['instruction'] != null)
        Text(t['request']['options']['instruction']),
      if (active) const Text('已受理 · 每 2 秒查询一次。关闭窗口或刷新不会取消任务。'),
      Wrap(
        spacing: 8,
        children: [
          OutlinedButton.icon(
            icon: const Icon(Icons.receipt_long_outlined),
            onPressed: () => showModelHistory(
              context,
              gateway,
              work: work,
              binding: t['binding'],
              bindingId: t['binding']?['id'],
            ),
            label: const Text('历史调用详情'),
          ),
          if (!active &&
              (t['kind'] != 'memory' || page!['covered'] < page!['count']) &&
              (t['kind'] != 'review' || t['decision'] == 'pending'))
            TextButton(
              onPressed: offline || pending != null
                  ? null
                  : () => _fork(t, review: t['kind'] == 'review'),
              child: const Text('换设置新建'),
            ),
          if (!active && t['decision'] == 'pending' && t['kind'] != 'review')
            TextButton(
              onPressed: offline || pending != null
                  ? null
                  : () => _fork(t, review: true),
              child: const Text('换设置重审原提案'),
            ),
        ],
      ),
      if (retry && (t['decision'] == null || t['decision'] == 'pending')) ...[
        Text(
          "按原条件重试。已发送的请求可能已计费。${t['binding']?['rollingAlias'] == true ? '模型别名可能指向不同版本。' : ''}",
        ),
        FilledButton.tonal(
          onPressed: offline || pending != null
              ? null
              : () => _launch('resume', retry: t['id']),
          child: const Text('仅继续未完成步骤'),
        ),
      ],
      if (steps.any((s) => s['status'] == 'stale'))
        const Text('来源已经变化。旧成果保留，请返回列表重新发起。'),
      if (t['candidate'] != null)
        ExpansionTile(
          title: const Text('查看正文候选'),
          children: [SelectableText(t['candidate'])],
        ),
      for (final step in steps) _step(step),
      if (!active && t['decision'] == 'pending')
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
            onPressed: pending != null
                ? null
                : () => _run(() async {
                    await _load();
                    if (!mounted) return;
                    kind = 'memory';
                    stalePreview = false;
                    settings = null;
                  }),
            child: const Text('转到补建与参数预览'),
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
          if (fixture || offline)
            Text(
              fixture ? '演示模式 · 使用固定示例，不调用付费模型' : '未配置模型 · 可预览参数和回看历史',
              style: Theme.of(context).textTheme.labelLarge,
            ),
          if (!busy && pending != null) ...[
            SelectableText("受理状态未知 · ${pending!.id}"),
            const Text('请按原编号刷新。重连后再打开本窗口也只会查询，不会再次生成。'),
            if (!checkedList)
              TextButton(
                onPressed: () => _run(() => _load()),
                child: const Text('核对任务列表'),
              ),
            if (checkedList &&
                !(page!['runs'] as List).any((r) => r['id'] == pending!.id))
              TextButton(
                onPressed: () => setState(() {
                  _uncertain[widget.owner] = null;
                  error = null;
                }),
                child: const Text('已核对列表，退出查询'),
              ),
          ],
          if (error != null)
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 88),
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
                if (pending == null) await widget.owner.load();
                if (mounted) await _load(pending?.id ?? task?['id']);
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
