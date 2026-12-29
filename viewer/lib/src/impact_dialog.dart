import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'controller.dart';
import 'gateway.dart';
import 'model_controls.dart';
import 'model_history_dialog.dart';

Future<void> showImpact(
  BuildContext context,
  WorkspaceController owner,
  int number, {
  String? trial,
}) => showDialog<void>(
  context: context,
  barrierDismissible: false,
  builder: (_) => ImpactDialog(owner: owner, number: number, trial: trial),
);

class ImpactDialog extends StatefulWidget {
  const ImpactDialog({
    super.key,
    required this.owner,
    required this.number,
    this.trial,
  });
  final WorkspaceController owner;
  final int number;
  final String? trial;
  @override
  State<ImpactDialog> createState() => _ImpactDialogState();
}

class _ImpactDialogState extends State<ImpactDialog> {
  late final detail = widget.owner.details!;
  late int number = widget.number;
  late String? trial = widget.trial;
  late int tab = trial == null ? 0 : 2;
  Json? data, advice;
  GenerationSettings? memorySettings, adviceSettings;
  bool busy = false;
  String? error;
  @override
  void initState() {
    super.initState();
    _run(_load);
  }

  Future<void> _load() async {
    advice = null;
    data = await detail.gateway.impact(detail.work, trial: trial);
  }

  Future<void> _run(Future<void> Function() action) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await action();
    } catch (e) {
      error = e is GatewayFailure ? e.message : '无法核对分析结果，请刷新。';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _submit(String op, Json payload) => _run(() async {
    final failure = op == 'rebuildMemory' && memorySettings != null
        ? await widget.owner.submitConfiguredMemory!(
            op,
            payload,
            data!['revision'],
            memorySettings!,
          )
        : await widget.owner.submitStory!(op, payload, data!['revision']);
    if (op == 'rebuildMemory' && failure == null) memorySettings = null;
    if (failure != null) {
      error = failure;
      await widget.owner.load();
    } else if (op == 'choosePlan') {
      trial = null;
    }
    await _load();
  });

  Future<void> _resolve(Json issue) async {
    var reason = '';
    final result = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('说明复查结论'),
        content: TextField(
          autofocus: true,
          maxLines: 3,
          decoration: const InputDecoration(labelText: '保留或修订的依据'),
          onChanged: (v) => reason = v.trim(),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              if (reason.isNotEmpty) Navigator.pop(context, reason);
            },
            child: const Text('仅完成此项'),
          ),
        ],
      ),
    );
    if (result != null && mounted) {
      await _submit('resolveImpact', {'id': issue['id'], 'reason': result});
    }
  }

  Future<void> _add(String target, bool isPlan) async {
    final result = await showDialog<Json>(
      context: context,
      builder: (context) =>
          _ConditionEditor(page: data!, target: target, isPlan: isPlan),
    );
    if (result != null && mounted) await _submit('addCondition', result);
  }

  List<Json> list(String key) => items(data![key], (e) => e as Json);
  String name(String id) {
    for (final e in list('events')) {
      if ([e['anchor'], e['proof'], e['fact']].contains(id)) {
        return "第 ${e['number']} 章 · ${e['text']}";
      }
    }
    for (final p in list('plans')) {
      if (p['target'] == id) return "第 ${p['first']} 章 · ${p['title']}";
      for (final o in p['outcomes']) {
        if (o['id'] == id) return o['label'];
      }
    }
    for (final r in list('conditions')) {
      if (r['source'] == id) return r['label'];
    }
    return '历史来源 $id';
  }

  Widget _check(Json c) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 5),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          "${c['label']} · ${c['reason']}",
          style: TextStyle(
            color: c['status'] == 'missing'
                ? Theme.of(context).colorScheme.error
                : null,
          ),
        ),
        if (c['support'] case final Json s)
          SelectableText("第 ${s['number']} 章 · 「${s['text']}」"),
        for (final path in c['paths'])
          SelectableText((path as List).map((v) => name(v)).join(' → ')),
      ],
    ),
  );

  Widget _review(Json r) => Card(
    child: Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            "第 ${r['number']} 章 · ${r['reason']}",
            style: Theme.of(context).textTheme.titleSmall,
          ),
          if (r['event'] case final Json e)
            SelectableText(
              "「${e['text']}」 · ${e['version']} [${e['start']}, ${e['end']})",
            ),
          for (final c in r['checks']) _check(c),
          if (r['version'] != r['current'])
            Text("原复查版本 ${r['version']}，请按当前版本 ${r['current']} 核对。"),
          if (r['pending'] == true)
            const Text('补建后可记录结论。')
          else
            TextButton(
              onPressed: () => _resolve(r),
              child: const Text('记录复查结论'),
            ),
        ],
      ),
    ),
  );
  List<Widget> _overview() => [
    if (list('chapters').length > data!['covered']) ...[
      Text("仅前 ${data!['covered']} 章记忆有效。未校验部分不作为当前事实。"),
      ModelOptions(
        gateway: detail.gateway,
        work: detail.work,
        kind: 'memory',
        label: '补建参数预览',
        enabled: !busy,
        value: memorySettings,
        onChanged: (v) => setState(() => memorySettings = v),
      ),
      FilledButton.tonal(
        onPressed: () => _submit('rebuildMemory', {}),
        child: const Text('分析改动并补建记忆'),
      ),
    ],
    for (final blocker in data!['blockers'])
      Text(
        blocker,
        style: TextStyle(color: Theme.of(context).colorScheme.error),
      ),
    Text(
      "未决复查 · ${list('reviews').length} 项",
      style: Theme.of(context).textTheme.titleMedium,
    ),
    for (final r in list('reviews')) _review(r),
    for (final c in list('chapters'))
      if (c['review'] == 1 &&
          !list('reviews').any((r) => r['number'] == c['number']))
        Text(
          c['node'] == null
              ? "第 ${c['number']} 章 · 补建后核对具体影响。"
              : "第 ${c['number']} 章 · 仍有整章复查，请在正文编辑器核对。",
        ),
    const Divider(),
    const Text('最近正文变化'),
    for (final change in list('changes'))
      ExpansionTile(
        title: Text(
          "第 ${change['number']} 章 · ${change['result'] == null
              ? '待校验'
              : change['result']['superseded'] == true
              ? '已被后续修改取代'
              : change['result']['restored'] == true
              ? '已恢复'
              : '已比较'}",
        ),
        subtitle: Text(
          "${change['beforeVersion']} → ${change['afterVersion']}",
        ),
        expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SelectableText("修改前 · ${change['before']}\n修改后 · ${change['after']}"),
          if (change['result'] == null) ...[
            for (final e in change['evidence'])
              Text("${e['status']} · ${e['quote']}"),
            for (final target in change['targets'])
              Text("潜在影响 · ${change['hints']?[target] ?? name(target)}"),
          ] else
            for (final key in ['removed', 'added', 'relocated'])
              for (final e in change['result'][key] ?? [])
                Text(
                  "${const {'removed': '撤回依据', 'added': '新增依据', 'relocated': '重定位'}[key]} · ${e['label']} · 「${e['text']}」",
                ),
        ],
      ),
  ];

  Widget _rule(Json r) {
    final candidate = r['status'] == 'candidate';
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text("${conditionModes[r['mode']]} · ${r['label']}"),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            "${conditionTypes[r['type']]} · ${const {'agent': 'Agent 候选', 'author': '作者指定', 'evidence': '已核实证据'}[r['origin']]}",
          ),
          Wrap(
            children: [
              if (candidate)
                TextButton(
                  onPressed: () => _submit('decideCondition', {
                    'id': r['id'],
                    'accept': true,
                  }),
                  child: const Text('确认依赖'),
                ),
              TextButton(
                onPressed: () => _submit(
                  candidate ? 'decideCondition' : 'removeCondition',
                  {'id': r['id'], if (candidate) 'accept': false},
                ),
                child: Text(candidate ? '拒绝候选' : '移除条件'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  List<Widget> _events() {
    final chapter = list(
      'chapters',
    ).where((c) => c['number'] == number).firstOrNull;
    return [
      if (chapter?['node'] == null)
        const Text('本章尚无有效记忆，请先补建。')
      else ...[
        Text(chapter!['verified'] ? '本章依赖已核对' : '请核对本章使用的条件。没有记录不能证明本章独立。'),
        for (final e in list('events').where((e) => e['number'] == number))
          ExpansionTile(
            title: Text(e['label']),
            subtitle: Text(
              "「${e['text']}」 · ${e['operation'] == 'remove' ? '撤回' : '成立'}",
            ),
            expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SelectableText(
                "事实 ${e['fact']}\n证据 ${e['version']} [${e['start']}, ${e['end']})",
              ),
              for (final c in e['checks'] ?? []) _check(c),
              for (final r in list('conditions'))
                if (r['target'] == e['anchor']) _rule(r),
              TextButton(
                onPressed: () => _add(e['anchor'], false),
                child: const Text('为事件指定依赖'),
              ),
            ],
          ),
        if (chapter['verified'] != true)
          OutlinedButton(
            onPressed: () =>
                _submit('verifyDependencies', {'node': chapter['node']}),
            child: const Text('已逐项核对本章依赖'),
          ),
      ],
      for (final r in list('conditions'))
        if (!r['target'].startsWith('plan:') &&
            !list('events').any((e) => e['anchor'] == r['target'])) ...[
          const Text('原目标事件已变化，保留历史约束'),
          _rule(r),
        ],
    ];
  }

  List<Widget> _plans() {
    final versions = list('versions');
    return [
      DropdownButtonFormField<String>(
        key: ValueKey(trial),
        initialValue: trial ?? '',
        isExpanded: true,
        decoration: const InputDecoration(labelText: '只读试算'),
        items: [
          const DropdownMenuItem(value: '', child: Text('当前选定规划')),
          for (final row in versions)
            DropdownMenuItem<String>(
              value: row['plan']['version'],
              child: Text(
                "第 ${row['plan']['first']} 章 · ${row['plan']['title']} · ${row['plan']['version']}",
                overflow: TextOverflow.ellipsis,
              ),
            ),
        ],
        onChanged: (v) => _run(() async {
          final id = v == '' ? null : v;
          final next = await detail.gateway.impact(detail.work, trial: id);
          if (id != null) {
            number = versions.firstWhere(
              (r) => r['plan']['version'] == id,
            )['plan']['first'];
          }
          trial = id;
          data = next;
          advice = null;
        }),
      ),
      if (trial != null) ...[
        const Text('以下为试算结果。选用此版仅更新规划，不修改已写正文。'),
        Wrap(
          children: [
            if (versions.any(
              (p) => p['plan']['version'] == trial && !p['selected'],
            ))
              FilledButton.tonal(
                onPressed: () => _submit('choosePlan', {'version': trial}),
                child: const Text('选用试算版本'),
              ),
            TextButton(
              onPressed: () => _run(() async {
                trial = null;
                await _load();
              }),
              child: const Text('结束试算'),
            ),
          ],
        ),
      ],
      for (final p in list(trial == null ? 'plans' : 'related'))
        ExpansionTile(
          key: ValueKey(p['version']),
          initiallyExpanded: p['version'] == trial || p['status'] == 'missing',
          title: Text("第 ${p['first']} 章 · ${p['title']}"),
          subtitle: Text(
            "${p['version']} · ${const {'met': '无已知缺口', 'planned': '前提尚属规划', 'missing': '前提有缺口'}[p['status']]}",
          ),
          expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (p['requires'] != '') Text("文字前提（需人工核实） · ${p['requires']}"),
            for (final c in p['checks']) _check(c),
            for (final r in list('conditions'))
              if (r['target'] == p['target']) _rule(r),
            TextButton(
              onPressed: () => _add(p['target'], true),
              child: const Text('指定必要条件'),
            ),
          ],
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final numbers = <int>{
      number,
      if (data != null)
        for (final c in list('chapters')) c['number'],
    }.toList()..sort();
    return AlertDialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 22),
      title: const Text('影响分析与复查'),
      content: SizedBox(
        width: 740,
        height: 610,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (busy) const LinearProgressIndicator(),
            if (error != null)
              Flexible(
                child: SingleChildScrollView(
                  child: Text(
                    error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              ),
            Expanded(
              child: AbsorbPointer(
                absorbing: busy,
                child: ListView(
                  key: ValueKey((tab, trial, number)),
                  children: [
                    if (data != null) ...[
                      Wrap(
                        spacing: 6,
                        children: [
                          for (final (i, label) in [
                            '变化与复查',
                            '事实与依赖',
                            '规划试算',
                          ].indexed)
                            ChoiceChip(
                              label: Text(label),
                              selected: tab == i,
                              onSelected: (_) => setState(() {
                                tab = i;
                                advice = null;
                              }),
                            ),
                        ],
                      ),
                      if (tab != 2)
                        DropdownButtonFormField<int>(
                          initialValue: number,
                          decoration: const InputDecoration(labelText: '核对章节'),
                          items: [
                            for (final n in numbers)
                              DropdownMenuItem(value: n, child: Text('第 $n 章')),
                          ],
                          onChanged: (v) => setState(() {
                            number = v!;
                            advice = null;
                          }),
                        ),
                      if ((tab == 2 && trial != null) ||
                          (tab != 2 && number <= list('chapters').length)) ...[
                        ModelOptions(
                          gateway: detail.gateway,
                          work: detail.work,
                          kind: 'impactAdvice',
                          value: adviceSettings,
                          enabled: !busy,
                          label: '深度分析参数预览',
                          onChanged: (v) => setState(() => adviceSettings = v),
                        ),
                        TextButton.icon(
                          icon: const Icon(Icons.find_in_page_outlined),
                          onPressed: () => _run(() async {
                            advice = await detail.gateway.advice(
                              detail.work,
                              data!['revision'],
                              tab == 2
                                  ? list('versions').firstWhere(
                                      (r) => r['plan']['version'] == trial,
                                    )['plan']['first']
                                  : number,
                              tab == 2 ? trial : null,
                              settings: adviceSettings,
                            );
                            adviceSettings = null;
                          }),
                          label: Text(
                            tab == 2 ? '请模型检查铺垫与后续条件' : '请模型深度分析第 $number 章',
                          ),
                        ),
                      ],
                      if (advice case final Json a) ...[
                        if (a['bindingId'] != null)
                          TextButton(
                            onPressed: () => showModelHistory(
                              context,
                              detail.gateway,
                              work: detail.work,
                              bindingId: a['bindingId'],
                            ),
                            child: const Text('影响建议调用详情'),
                          ),
                        SelectableText(a['advice']),
                        Text("候选意见 · ${a['units']} UTF-16 · 1 次调用"),
                        ExpansionTile(
                          title: const Text('核对模型输入与用量'),
                          children: [
                            SelectableText(
                              const JsonEncoder.withIndent('  ').convert({
                                'input': a['input'],
                                'usage': a['usage'],
                              }),
                            ),
                          ],
                        ),
                        TextButton(
                          onPressed: () => setState(() => advice = null),
                          child: const Text('忽略建议'),
                        ),
                      ],
                      const Divider(),
                      ...switch (tab) {
                        0 => _overview(),
                        1 => _events(),
                        _ => _plans(),
                      },
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: busy
              ? null
              : () => _run(() async {
                  await widget.owner.load();
                  await _load();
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
}

class _ConditionEditor extends StatefulWidget {
  const _ConditionEditor({
    required this.page,
    required this.target,
    required this.isPlan,
  });
  final Json page;
  final String target;
  final bool isPlan;
  @override
  State<_ConditionEditor> createState() => _ConditionEditorState();
}

class _ConditionEditorState extends State<_ConditionEditor> {
  String mode = 'present', type = 'cause';
  String? source;
  Widget field(
    String label,
    Map<String, String> values,
    String? initial,
    ValueChanged<String> change,
  ) => DropdownButtonFormField<String>(
    key: ValueKey((label, mode)),
    initialValue: initial,
    isExpanded: true,
    decoration: InputDecoration(labelText: label),
    items: [
      for (final e in values.entries)
        DropdownMenuItem(
          value: e.key,
          child: Text(e.value, overflow: TextOverflow.ellipsis),
        ),
    ],
    onChanged: (v) => setState(() => change(v!)),
  );
  @override
  Widget build(BuildContext context) {
    final sources = <String, String>{};
    if (mode == 'outcome') {
      for (final p in widget.page['plans']) {
        if (p['target'] == widget.target) continue;
        for (final o in p['outcomes']) {
          sources[o['id']] = "第 ${p['first']} 章 · ${o['label']}";
        }
      }
    } else {
      final target = (widget.page['events'] as List)
          .where((e) => e['anchor'] == widget.target)
          .firstOrNull;
      for (final e in widget.page['events']) {
        if (target != null &&
            mode != 'absent' &&
            (e['number'] > target['number'] ||
                e['number'] == target['number'] &&
                    e['end'] > target['start'])) {
          continue;
        }
        if (e['operation'] == 'set') {
          sources[e[mode == 'via' ? 'proof' : 'fact']] =
              "第 ${e['number']} 章 · ${e['label']} · ${e['text']}";
        }
      }
    }
    return AlertDialog(
      title: const Text('指定依赖'),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              field('依赖类型', conditionTypes, type, (v) => type = v),
              field(
                '成立方式',
                {...conditionModes}
                  ..removeWhere((k, _) => !widget.isPlan && k == 'outcome'),
                mode,
                (v) {
                  mode = v;
                  source = null;
                },
              ),
              field('依据', sources, source, (v) => source = v),
              if (sources.isEmpty) const Text('暂无可用来源，请先补建记忆或选定前序规划。'),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: source == null
              ? null
              : () => Navigator.pop(context, <String, dynamic>{
                  'target': widget.target,
                  'source': source,
                  'type': type,
                  'mode': mode,
                }),
          child: const Text('保存依赖'),
        ),
      ],
    );
  }
}
