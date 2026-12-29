import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:novel_contracts/novel_contracts.dart';

import 'library_gateway.dart';
import 'gateway.dart';
import 'model_history_dialog.dart';

class TaskDetails extends StatelessWidget {
  const TaskDetails({
    super.key,
    required this.gateway,
    required this.work,
    required this.request,
    this.id,
  });
  final ScopedGateway gateway;
  final String work, request;
  final String? id;
  @override
  Widget build(BuildContext context) => TextButton.icon(
    icon: const Icon(Icons.manage_search),
    label: const Text('查看实际输入与补读记录'),
    onPressed: () {
      final task = gateway.taskDetails(work, request, id: id);
      showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('任务上下文快照'),
          content: SizedBox(
            width: 680,
            height: 520,
            child: FutureBuilder<Json>(
              future: task,
              builder: (context, s) {
                if (s.hasError) {
                  return Text(
                    s.error is GatewayFailure
                        ? (s.error as GatewayFailure).message
                        : '无法核对任务快照。',
                  );
                }
                if (!s.hasData) {
                  return const Center(child: CircularProgressIndicator());
                }
                return _body(context, s.data!);
              },
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('返回'),
            ),
          ],
        ),
      );
    },
  );
  Widget _body(BuildContext context, Json data) {
    final s = data['snapshot'] as Json;
    final attempts = data['attempts'] as List;
    final selector = s['selection'];
    final generation = s['generation'];
    final inputs = generation['input'];
    return ListView(
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: () => showModelHistory(
              context,
              gateway,
              work: work,
              bindingId: data['bindingId'],
            ),
            icon: const Icon(Icons.history),
            label: const Text('查看模型调用详情'),
          ),
        ),
        Text(
          '截至第 ${s['until']} 章 · ${inputs['viewpoint'] ?? '作者视角'} · ${s['provider']}',
        ),
        Text('选材 ${selector == null ? 0 : 1} 次 · 生成尝试 ${attempts.length} 次'),
        Text('作者要求 · ${s['instruction']}'),
        Text(
          "本地读取 · 正文及资料 ${(s['reads'] as List).fold<int>(0, (total, r) => total + (r['localUnits'] as int? ?? 0))} UTF-16",
        ),
        if (selector != null)
          Text(
            "选材目录 · ${selector['input']['knowledgeCatalog'].length} 项资料，${selector['input']['evidenceCatalog'].length} 处证据",
          ),
        for (final warning in s['warnings'])
          Text(
            warning,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        const Divider(),
        for (final r in s['reads'])
          ListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: Text(
              "${r['reason']}${r['steps'] == null ? '' : ' · ${r['steps'].join('、')}'}",
            ),
            subtitle: SelectableText(switch (r['kind']) {
              'chapter' || 'evidence' =>
                '第 ${r['number']} 章 · ${r['versionId']} · [${r['start']}, ${r['end']}) · ${r['end'] - r['start']} UTF-16',
              'memory' => '${r['count']} 项 · ${r['node']}',
              'summary' => '第 ${r['first']}–${r['last']} 章 · ${r['source']}',
              'document' =>
                '${r['libraryId']} / ${r['documentId']} · ${r['versionId']}',
              'plan' => '规划版本 ${r['version']}',
              _ => '${r['id']}',
            }),
          ),
        for (final (name, step) in [('选材', selector), ('生成', generation)])
          if (step != null)
            ExpansionTile(
              title: Text('$name · ${step['units']} UTF-16'),
              children: [
                if ((step['usage'] as Map).isNotEmpty)
                  Text(_tokens(step['usage'])),
                SelectableText(
                  const JsonEncoder.withIndent('  ').convert(step['input']),
                ),
              ],
            ),
        for (final a in attempts)
          Text(
            '第 ${a['attempt']} 次生成 · ${a['usage'] == null
                ? '未收到结果'
                : (a['usage'] as Map).isEmpty
                ? '未返回用量'
                : _tokens(a['usage'])}',
          ),
        ExpansionTile(
          title: const Text('快照与完整校验来源'),
          children: [
            SelectableText(s['id']),
            SelectableText(
              const JsonEncoder.withIndent('  ').convert(s['basis']),
            ),
          ],
        ),
      ],
    );
  }

  String _tokens(Map usage) =>
      '输入 ${usage['inputTokens'] ?? '未知'} · 输出 ${usage['outputTokens'] ?? '未知'} token';
}

class PointQuery extends StatefulWidget {
  const PointQuery({super.key, required this.details, required this.until});
  final WorkDetails details;
  final int until;
  @override
  State<PointQuery> createState() => _PointQueryState();
}

class _PointQueryState extends State<PointQuery> {
  final viewer = TextEditingController(),
      subject = TextEditingController(),
      forecast = TextEditingController();
  String? message;
  Json? result;
  bool busy = false;
  @override
  void dispose() {
    viewer.dispose();
    subject.dispose();
    forecast.dispose();
    super.dispose();
  }

  Future<void> lookup() async {
    setState(() {
      busy = true;
      message = null;
      result = null;
    });
    try {
      final d = widget.details;
      final data = await d.gateway.inspectPoint(d.work, widget.until, {
        if (viewer.text.trim().isNotEmpty) 'viewpoint': viewer.text.trim(),
        if (subject.text.trim().isNotEmpty) 'subject': subject.text.trim(),
        if (forecast.text.trim().isNotEmpty) 'forecast': forecast.text.trim(),
      });
      if (mounted) setState(() => result = data);
    } catch (e) {
      if (mounted) {
        setState(() => message = e is GatewayFailure ? e.message : '无法读取该时点。');
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text('第 ${widget.until} 章末 · 状态查询'),
    content: SizedBox(
      width: 540,
      height: 470,
      child: ListView(
        children: [
          for (final (c, label) in [
            (viewer, '人物视角（留空看全部）'),
            (subject, '人物或道具（精确名称）'),
            (forecast, '对照未来章号（仅作者查看预期）'),
          ])
            TextField(
              controller: c,
              enabled: !busy,
              decoration: InputDecoration(labelText: label),
              onChanged: (_) => setState(() => result = null),
            ),
          FilledButton.tonal(
            onPressed: busy ? null : lookup,
            child: const Text('查询已保存状态 · 不调用模型'),
          ),
          if (message != null) Text(message!),
          if (result case final Json data) ...[
            if ((data['facts'] as List).isEmpty) const Text('没有匹配的有效事实。'),
            for (final f in data['facts'])
              ListTile(
                title: Text(
                  "${f['subject']} · ${f['property']} · ${f['value']}",
                ),
                subtitle: Text(
                  "${f['observer'] ?? '客观'} · 第 ${f['number']} 章 · ${f['evidence']['text']}",
                ),
              ),
            for (final h in data['hypotheses'] ?? []) ...[
              ListTile(
                title: Text("预期 · ${h['plan']['title']}"),
                subtitle: Text(
                  "待验证前提 · ${h['unverified']}\n预期结果 · ${h['plan']['outcomes'].join('、')}",
                ),
              ),
              for (final p in h['premises'] ?? [])
                Text(
                  "依据 ${p['version']} · 已验证 ${p['confirmed'].join('、')} · 待验证 ${p['unverified'].join('、')}",
                ),
            ],
          ],
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('返回'),
      ),
    ],
  );
}
