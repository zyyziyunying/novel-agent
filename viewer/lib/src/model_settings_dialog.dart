import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:novel_contracts/novel_contracts.dart';

import 'gateway.dart';
import 'library_gateway.dart';
import 'model_labels.dart';
import 'model_role_editor.dart';

Future<void> showModelSettings(
  BuildContext context,
  ScopedGateway gateway, {
  String? work,
  String? title,
}) => showDialog<void>(
  context: context,
  barrierDismissible: false,
  builder: (_) =>
      ModelOptionsDialog(gateway: gateway, work: work, title: title),
);

class ModelOptionsDialog extends StatefulWidget {
  const ModelOptionsDialog({
    super.key,
    required this.gateway,
    this.work,
    this.title,
    this.kind = 'settings',
    this.reviews = const [],
    this.note,
    this.initial,
  });
  final ScopedGateway gateway;
  final String? work, title, note;
  final String kind;
  final List<String> reviews;
  final GenerationSettings? initial;

  @override
  State<ModelOptionsDialog> createState() => _ModelOptionsState();
}

String _id() => List.generate(
  4,
  (_) => Random.secure().nextInt(1 << 30).toRadixString(36),
).join('-');
typedef _Fields = Map<ModelRole, Json>;

_Fields _copy(_Fields input) => {
  for (final e in input.entries) e.key: {...e.value},
};

class _Draft {
  _Draft(this.revision, this.version, this.base, this.name)
    : fields = _copy(base);
  int revision;
  final ProfileVersion version;
  String name;
  _Fields base;
  final _Fields fields;
  bool copied = false;
  SettingsChange? uncertain;

  bool get dirty =>
      copied ||
      uncertain != null ||
      name != version.data['name'] ||
      _differences(base, fields).isNotEmpty;

  List<Json> get errors => [
    for (final e in fields.entries)
      for (final f in e.value.entries)
        if (f.value is String &&
            !{'model', 'provider', 'thinking'}.contains(f.key))
          if (numberProblem(f.key, f.value, e.key) case final String problem)
            {'field': f.key, 'role': e.key.name, 'message': problem},
  ];

  Json get overrides => {
    'roles': <String, dynamic>{
      for (final e in fields.entries)
        if (e.value.isNotEmpty)
          e.key.name: <String, dynamic>{
            for (final f in e.value.entries)
              f.key:
                  f.value is! String ||
                      {'model', 'provider', 'thinking'}.contains(f.key)
                  ? f.value
                  : {'temperature', 'topP'}.contains(f.key)
                  ? num.parse(f.value)
                  : int.parse(f.value),
          },
    },
  };

  // Reapply changed fields only, preserving unrelated edits from other pages.
  void merge(_Fields latest) {
    final merged = _copy(latest);
    for (final role in ModelRole.values) {
      final old = base[role] ?? {};
      final patch = fields[role] ?? {};
      for (final field in modelFields) {
        // Provider and model form a single override even if only the alias changed.
        if (_same(old, patch, field) &&
            (field != 'provider' || _same(old, patch, 'model')) &&
            (field != 'model' || _same(old, patch, 'provider'))) {
          continue;
        }
        if (patch.containsKey(field)) {
          (merged[role] ??= {})[field] = patch[field];
        } else {
          merged[role]?.remove(field);
        }
      }
    }
    fields
      ..clear()
      ..addAll(merged);
    base = latest;
  }
}

bool _same(Json a, Json b, String field) =>
    a.containsKey(field) == b.containsKey(field) &&
    a[field]?.toString() == b[field]?.toString();

List<String> _differences(_Fields a, _Fields b) {
  String display(Json j, String k) => !j.containsKey(k)
      ? '继承'
      : j[k] == null
      ? '不发送'
      : k == 'thinking'
      ? thinkingLabel(j[k])
      : j[k].toString();
  final lines = <String>[];
  for (final role in ModelRole.values) {
    final left = a[role] ?? {}, right = b[role] ?? {};
    for (final field in modelFields) {
      if (!_same(left, right, field)) {
        lines.add(
          '${roleLabel(role.name)} · ${fieldLabel(field)}    ${display(left, field)} → ${display(right, field)}',
        );
      }
    }
  }
  return lines;
}

// Never persist author input in the browser. A reconnect transfers only the
// workbench's existing session key. Task overrides live in the caller instead.
final _confirmedPreviews = Expando<SettingsPreview>();
final _sessions = Expando<Map<String?, _Draft>>();

class _ModelOptionsState extends State<ModelOptionsDialog> {
  late final drafts = _sessions[widget.gateway.settingsSession] ??= {};
  late bool workScope =
      !temporary && widget.work != null && drafts.containsKey(widget.work);
  bool get temporary => widget.kind != 'settings';
  String? get scope => workScope ? widget.work : null;
  late final roles = SettingsPreviewRequest.fromJson({
    'work': ?widget.work,
    'kind': widget.kind,
    if (widget.reviews.isNotEmpty) 'reviews': widget.reviews,
  }).roles;
  late ModelRole role = roles.firstWhere(
    (r) => r != ModelRole.selection,
    orElse: () => roles.first,
  );
  SettingsCatalog? catalog;
  _Draft? draft;
  SettingsPreview? preview, earlier;
  String? error, notice;
  bool busy = false, checking = false, changed = false, saving = false;
  int epoch = 0, generation = 0;
  late final scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    scroll.dispose();
    super.dispose();
  }

  _Draft from(SettingsCatalog c) => _Draft(
    c.data['configRevision'],
    c.selected,
    workScope ? c.workOverrides.roles : c.selected.overrides.roles,
    c.selected.data['name'],
  );

  String failure(Object e) => switch (e) {
    GatewayFailure f => f.message,
    FormatException f => f.message,
    _ => '无法核对设置，请检查连接后重试。',
  };

  Future<void> _load({
    String? version,
    String? message,
    bool discard = false,
  }) async {
    final token = ++epoch;
    setState(() {
      busy = true;
      checking = false;
      error = null;
    });
    try {
      final c = await widget.gateway.modelSettings(work: widget.work);
      final candidate = version == null || version == c.selected.id
          ? c
          : await widget.gateway.modelSettings(
              work: widget.work,
              version: version,
            );
      if (!mounted || epoch != token) return;
      if (c.data['configRevision'] != candidate.data['configRevision']) {
        throw const GatewayFailure('读取期间配置已更改，请重新刷新。');
      }
      catalog = c;
      if (temporary) {
        final original = widget.initial;
        if (preview != null &&
            preview!.data['configRevision'] != c.data['configRevision']) {
          earlier = preview;
        } else if (original != null &&
            original.data['configRevision'] != c.data['configRevision']) {
          earlier ??= _confirmedPreviews[original];
        }
        final patch = original?.data['temporary'];
        final input = patch == null
            ? <ModelRole, Json>{}
            : ModelOverrides.fromJson(patch).roles;
        draft ??= _Draft(c.data['configRevision'], c.selected, {
          for (final r in roles)
            if (input.containsKey(r)) r: input[r]!,
        }, '');
        if (message != null) {
          notice = message;
        } else if (original != null &&
            original.data['configRevision'] != c.data['configRevision']) {
          notice = '原预览已过期，已保留本次调整。请核对最新生效值。';
        }
      } else {
        if (discard) drafts.remove(scope);
        draft = drafts[scope] ?? from(candidate);
        notice = message ?? (draft!.dirty ? '已恢复未保存的草稿。' : null);
      }
      changed = !temporary && draft!.revision != c.data['configRevision'];
      preview = null;
      generation++;
      setState(() {
        busy = false;
      });
      await _preview();
    } catch (e) {
      if (mounted && token == epoch) {
        setState(() {
          busy = false;
          error = failure(e);
        });
      }
    }
  }

  SettingsPreviewRequest get request => SettingsPreviewRequest.fromJson({
    'kind': widget.kind,
    'work': ?(temporary ? widget.work : scope),
    if (widget.reviews.isNotEmpty) 'reviews': widget.reviews,
    if (!temporary || draft!.fields.values.any((f) => f.isNotEmpty))
      (temporary
              ? 'temporary'
              : workScope
              ? 'workDraft'
              : 'workspaceDraft'):
          draft!.overrides,
  });

  Future<void> _preview() async {
    final token = ++epoch;
    setState(() {
      checking = true;
      error = null;
    });
    try {
      if (draft!.errors.isNotEmpty) return;
      final q = request;
      final p = await widget.gateway.previewSettings(q);
      if (!mounted || token != epoch) return;
      if (q.digest != p.data['requestDigest']) {
        throw const GatewayFailure('预览与当前设置不匹配，请刷新。');
      }
      if (catalog!.data['configRevision'] != p.data['configRevision']) {
        changed = true;
        return;
      }
      preview = p;
    } catch (e) {
      if (mounted && token == epoch) error = failure(e);
    } finally {
      if (mounted && token == epoch) {
        setState(() {
          checking = false;
        });
      }
    }
  }

  void _remember() {
    if (temporary) return;
    if (draft!.dirty) {
      drafts[scope] = draft!;
    } else {
      drafts.remove(scope);
    }
  }

  void _edit(void Function() update, {bool recreate = false}) {
    setState(() {
      update();
      if (recreate) generation++;
      notice = null;
      _remember();
    });
    _preview();
  }

  void _field(String key, Object? value, {bool inherit = false}) {
    _edit(() {
      final f = draft!.fields[role] ??= {};
      if (key == 'model') {
        if (inherit) {
          f
            ..remove('provider')
            ..remove('model');
        } else {
          final pair = (value as String).split('/');
          f['provider'] = pair.first;
          f['model'] = pair.last;
        }
      } else if (inherit) {
        f.remove(key);
      } else {
        f[key] = value;
      }
      if (f.isEmpty) draft!.fields.remove(role);
    });
  }

  Future<bool> _confirm(String title, String detail, String label) =>
      showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(title),
          content: SingleChildScrollView(child: Text(detail)),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(label),
            ),
          ],
        ),
      ).then((r) => r == true);

  Future<void> _refresh() async {
    final d = draft;
    if (d == null || temporary || !d.dirty) {
      await _load();
      return;
    }
    await _load();
    if (!mounted || error != null || !changed) return;
    final current = catalog!;
    final diff = _differences(
      workScope
          ? current.workOverrides.roles
          : current.selected.overrides.roles,
      d.fields,
    );
    if (await _confirm(
          '核对配置修订 ${current.data["configRevision"]}',
          [
            '当前启用「${current.selected.data["name"]}」。下列差异从最新配置指向草稿。',
            if (diff.isEmpty) '未发现字段差异。' else ...diff,
            workScope ? '继续会保留本页改动并合入其他字段的最新值，请再次检查后保存。' : '草稿仍将另存为新版本，启用方案不变。',
          ].join('\n\n'),
          '保留草稿并刷新',
        ) &&
        mounted) {
      if (workScope) d.merge(current.workOverrides.roles);
      d.revision = current.data['configRevision'];
      changed = false;
      _edit(() {}, recreate: true);
    }
  }

  Future<void> _savePreset() async {
    final base = catalog!.selected;
    final edited = preview!.roles.where(
      (r) => draft!.fields[r.role]?.isNotEmpty == true,
    );
    final labels = edited.map((r) => roleLabel(r.role.name)).join('、');
    var name = '$labels · 常用';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, redraw) => AlertDialog(
          title: const Text('另存为工作区方案'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '将 $labels 的本次生效参数（含继承值）复制到新方案，其他角色沿用「${base.data["name"]}」。保存后需另行启用。',
                ),
                const SizedBox(height: 16),
                TextFormField(
                  initialValue: name,
                  onChanged: (s) => redraw(() => name = s.trim()),
                  decoration: const InputDecoration(
                    labelText: '方案名称',
                    border: OutlineInputBorder(),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: name.isEmpty ? null : () => Navigator.pop(ctx, true),
              child: const Text('确认另存'),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true || !mounted) return;
    final id = _id();
    final command = SettingsChange.fromJson({
      'action': 'save',
      'expectedConfigRevision': catalog!.data['configRevision'],
      'requestId': 'config-$id',
      'profile': 'profile-$id',
      'name': name,
      'parent': base.id,
      'overrides': {
        'roles': <String, dynamic>{
          for (final e in base.overrides.roles.entries) e.key.name: e.value,
          for (final r in edited) r.role.name: r.parameters.values,
        },
      },
    });
    await _write('save', retry: command);
  }

  Future<void> _write(String action, {SettingsChange? retry}) async {
    if (busy) return;
    final d = draft!;
    final id = _id();
    final save = action == 'save';
    final command =
        retry ??
        SettingsChange.fromJson({
          'requestId': 'config-$id',
          'expectedConfigRevision': d.revision,
          'action': action,
          if (save) ...{
            'profile': d.copied || d.version.id == compatibilityVersion
                ? 'profile-$id'
                : d.version.data['profile'],
            'name': d.name.trim(),
            'parent': d.version.id,
          },
          if (save || action == 'setWork') 'overrides': d.overrides,
          if (action == 'activate' || action == 'restore')
            'version': d.version.id,
          if (action == 'setWork' || action == 'clearWork') 'work': scope,
        });
    ++epoch;
    setState(() {
      busy = true;
      saving = true;
      error = null;
      notice = null;
    });
    try {
      final result = await widget.gateway.changeSettings(command);
      if (!mounted) return;
      saving = false;
      if (temporary) {
        d.uncertain = null;
        await _load(message: '常用方案已保存，尚未启用。本次参数不变。');
        return;
      }
      drafts.remove(scope);
      draft = null;
      final message = switch (action) {
        'save' => '已保存新版本，尚未启用。',
        'setWork' => '已保存本作品覆盖，其他作品不变。',
        'clearWork' => '已清除本作品覆盖，改为继承工作区。',
        'restore' => '已恢复为所选版本。',
        _ => '已启用所选版本。',
      };
      await _load(version: save ? result.selected.id : null, message: message);
    } catch (e) {
      if (!mounted) return;
      final conflict =
          e is SettingsRevisionConflict ||
          e is GatewayFailure && e.code == 'config_revision_conflict';
      d.uncertain = e is GatewayFailure && e.uncertain ? command : null;
      _remember();
      setState(() {
        busy = false;
        saving = false;
        changed |= conflict;
        error = conflict ? '已有其他页面更改配置。草稿已保留，请核对差异。' : failure(e);
      });
    }
  }

  List<Json> get conflicts => [
    ...?draft?.errors,
    if (draft?.errors.isEmpty == true)
      for (final c in preview?.conflicts ?? <SettingsConflict>[]) c.data,
  ];
  RoleSnapshot? snapshot(ModelRole r) =>
      preview?.roles.where((s) => s.role == r).firstOrNull;

  Future<void> _compare() async {
    final d = draft!;
    final lines = _differences(
      workScope
          ? catalog!.workOverrides.roles
          : catalog!.selected.overrides.roles,
      d.fields,
    );
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(workScope ? '已保存覆盖 → 草稿' : '启用版本 → 所选方案'),
        content: SingleChildScrollView(
          child: Text(lines.isEmpty ? '两者的覆盖字段相同。' : lines.join('\n\n')),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭对比'),
          ),
        ],
      ),
    );
  }

  Future<void> _select(String version) async {
    if (draft!.dirty && !await _confirm('切换方案？', '将丢弃当前未保存的工作区草稿。', '丢弃并切换')) {
      return;
    }
    if (mounted) await _load(version: version, discard: true);
  }

  String phase(ModelRole r) => switch (r) {
    ModelRole.selection => '可能 · 按需选材',
    ModelRole.memory => '可能 · 每章最多 1 次，可复用',
    ModelRole.summary => '可能 · 同源可复用',
    ModelRole.continuity ||
    ModelRole.style when widget.kind != 'review' => '候选提交后执行',
    _ => '必经 · 1 次',
  };

  List<Widget> _previewChanges() {
    final old = earlier;
    final current = preview;
    if (old == null || current == null || !old.valid || !current.valid) {
      return [];
    }
    _Fields values(SettingsPreview p) => {
      for (final r in p.roles) r.role: r.parameters.values,
    };
    final differences = _differences(values(old), values(current));
    return [
      Text(
        '配置 r${old.data["configRevision"]} → r${current.data["configRevision"]} · ${differences.isEmpty ? "生效参数未变" : "请核对参数变化"}',
        style: Theme.of(context).textTheme.titleSmall,
      ),
      for (final line in differences) Text(line),
      const SizedBox(height: 8),
    ];
  }

  String _outputEstimate(String unit) {
    if (preview == null || checking || conflicts.isNotEmpty || changed) {
      return '等待核对参数和费用依据。';
    }
    var cost = 0.0;
    for (final r in preview!.roles) {
      final v = r.parameters.values;
      final rate = referenceRates[v['model']];
      if (v['provider'] != 'deepseek' || rate == null) {
        return '费用未知，缺少对应模型的参考单价。';
      }
      cost += (v['maxOutputTokens'] as int) * rate.output / 1000000;
    }
    return '$unit仅输出部分约 0–${cost.toStringAsFixed(6)} 元（按 $referencePriceVersion 高峰快照，不含重试）。实际输入、缓存命中和总费用未知。';
  }

  Widget _overview() {
    final limit = preview?.roles.fold<int>(
      0,
      (sum, r) => sum + (r.parameters.values['maxOutputTokens'] as int),
    );
    final perUnit = widget.kind == 'memory'
        ? '每章'
        : widget.kind == 'summary'
        ? '每个摘要'
        : '本次';
    final excluded = [
      'continuity',
      'style',
    ].where((k) => !widget.reviews.contains(k)).map(roleLabel);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ..._previewChanges(),
        if (widget.note != null) Text(widget.note!),
        const Text('仅本次生效，下一次恢复原方案。'),
        if (widget.kind == 'discussion')
          TextButton.icon(
            onPressed: () {
              setState(() => role = ModelRole.discussion);
              _field('thinking', 'high');
            },
            icon: const Icon(Icons.psychology_outlined),
            label: const Text('本轮深入推演 · 高'),
          ),
        if ({'write', 'edit', 'review'}.contains(widget.kind) &&
            excluded.isNotEmpty)
          Text('跳过 · ${excluded.join("、")}'),
        if (limit != null && conflicts.isEmpty && !checking && !changed)
          Text('$perUnit输出范围 0–$limit token（不含重试），不代表成稿字数。'),
        Text(switch (catalog!.data['mode']) {
          'fixture' => '演示输出不计费，无法推断真实用量。',
          'offline' => '离线可预览，未连接模型。',
          _ => _outputEstimate(perUnit),
        }),
        const SizedBox(height: 8),
      ],
    );
  }

  Widget _profiles() {
    final c = catalog!;
    final d = draft!;
    final current = c.selected;
    final versions = c.data['versions'] as List;
    final readOnly = d.version.id == compatibilityVersion;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (widget.work != null) ...[
          SegmentedButton<bool>(
            showSelectedIcon: true,
            segments: const [
              ButtonSegment(value: false, label: Text('工作区方案')),
              ButtonSegment(value: true, label: Text('本作品覆盖')),
            ],
            selected: {workScope},
            onSelectionChanged: (set) {
              setState(() {
                workScope = set.single;
                draft = null;
                preview = null;
                changed = false;
              });
              _load();
            },
          ),
          const SizedBox(height: 10),
        ],
        if (workScope) ...[
          Text('只影响《${widget.title ?? widget.work}》。未指定的字段跟随工作区。'),
        ] else ...[
          DropdownButtonFormField<String>(
            key: ValueKey(d.version.id),
            initialValue: versions.any((v) => v['id'] == d.version.id)
                ? d.version.id
                : null,
            decoration: const InputDecoration(
              labelText: '方案版本',
              border: OutlineInputBorder(),
              isDense: true,
            ),
            isExpanded: true,
            items: [
              for (final v in versions.reversed)
                DropdownMenuItem<String>(
                  value: v['id'],
                  child: Text(
                    '${v["name"]} · ${v["id"]}${v["id"] == current.id ? " · 启用中" : ""}',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            onChanged: (version) {
              if (version != null && version != d.version.id) _select(version);
            },
          ),
          if (d.copied || d.dirty || !readOnly) ...[
            const SizedBox(height: 12),
            TextFormField(
              key: ValueKey('name-${d.version.id}-${d.copied}'),
              initialValue: d.name,
              decoration: InputDecoration(
                labelText: '方案名称',
                border: const OutlineInputBorder(),
                isDense: true,
                errorText: d.name.trim().isEmpty ? '请填写名称' : null,
              ),
              onChanged: (s) => setState(() {
                d.name = s;
                _remember();
              }),
            ),
          ],
        ],
        Wrap(
          spacing: 4,
          children: [
            if (!workScope)
              TextButton.icon(
                onPressed: d.copied
                    ? null
                    : () => setState(() {
                        d.copied = true;
                        d.name = '${d.name} 副本';
                        notice = '已复制到草稿，可继续编辑。';
                        _remember();
                      }),
                icon: const Icon(Icons.copy, size: 17),
                label: const Text('复制方案'),
              ),
            TextButton.icon(
              onPressed: _compare,
              icon: const Icon(Icons.difference_outlined, size: 17),
              label: Text(workScope ? '查看差异' : '版本对比'),
            ),
            if (d.dirty)
              TextButton(
                onPressed: () async {
                  if (await _confirm('丢弃未保存修改？', '已保存的版本与作品覆盖不受影响。', '确认丢弃') &&
                      mounted) {
                    await _load(discard: true);
                  }
                },
                child: const Text('丢弃草稿'),
              ),
            if (workScope && c.workOverrides.roles.isNotEmpty)
              TextButton(
                onPressed: changed || d.dirty
                    ? null
                    : () async {
                        if (await _confirm(
                              '清除本作品覆盖？',
                              '《${widget.title ?? widget.work}》将恢复继承工作区方案，已保存的其他作品不变。',
                              '清除覆盖',
                            ) &&
                            mounted) {
                          await _write('clearWork');
                        }
                      },
                child: const Text('清除作品覆盖'),
              ),
          ],
        ),
        if (!workScope && !d.dirty && readOnly)
          const Text('内置版本只读，编辑后可另存为新版本。'),
        const SizedBox(height: 8),
      ],
    );
  }

  String _detail(ModelRole r) {
    if (conflicts.any((c) => c['role'] == r.name)) return '⚠ 需要调整';
    final p = snapshot(r);
    if (p == null) return '等待校验';
    final values = p.parameters.values;
    return '${values["model"]} · ${thinkingLabel(values["thinking"])}';
  }

  Widget _entry(ModelRole r) {
    final theme = Theme.of(context);
    final selected = r == role;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Material(
        color: selected
            ? theme.colorScheme.secondaryContainer
            : Colors.transparent,
        borderRadius: BorderRadius.circular(12),
        child: ListTile(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          contentPadding: const EdgeInsets.symmetric(horizontal: 12),
          dense: true,
          selected: selected,
          title: Text(
            '${roleLabel(r.name)}${draft!.fields[r]?.isNotEmpty == true ? " · 已指定" : ""}',
            style: theme.textTheme.titleSmall,
          ),
          subtitle: Text([_detail(r), if (temporary) phase(r)].join('\n')),
          onTap: () => setState(() => role = r),
        ),
      ),
    );
  }

  Widget _body(bool wide) {
    final c = catalog!;
    final d = draft!;
    final editor = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '启用中 · ${c.selected.data["name"]}（${c.selected.id}）',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 10),
        if (temporary) _overview() else _profiles(),
        if (!wide) ...[
          if (temporary) ...[
            for (final r in roles) _entry(r),
          ] else
            DropdownButtonFormField<ModelRole>(
              key: ValueKey('role-${role.name}'),
              initialValue: role,
              isExpanded: true,
              decoration: const InputDecoration(
                labelText: '选择角色',
                border: OutlineInputBorder(),
                isDense: true,
              ),
              items: [
                for (final r in roles)
                  DropdownMenuItem(
                    value: r,
                    child: Text(
                      '${roleLabel(r.name)} · ${_detail(r)}',
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              onChanged: (r) {
                if (r != null) setState(() => role = r);
              },
            ),
          const SizedBox(height: 8),
        ],
        RoleEditor(
          key: ValueKey('${role.name}-$generation'),
          role: role,
          fields: d.fields[role] ?? {},
          snapshot: snapshot(role),
          capabilities: c.capabilities,
          conflicts: conflicts.where((v) => v['role'] == role.name).toList(),
          onChange: _field,
          onReset: () => _edit(() => d.fields.remove(role), recreate: true),
        ),
      ],
    );
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (wide) ...[
          SizedBox(
            width: 236,
            child: ListView(
              primary: false,
              padding: const EdgeInsets.all(10),
              children: [for (final r in roles) _entry(r)],
            ),
          ),
          const VerticalDivider(width: 1),
        ],
        Expanded(
          child: SingleChildScrollView(
            controller: scroll,
            padding: EdgeInsets.all(wide ? 22 : 14),
            child: editor,
          ),
        ),
      ],
    );
  }

  Future<void> _confirmPreview() async {
    final p = preview!;
    final bound = p.bind(request);
    final token = ++epoch;
    setState(() => checking = true);
    try {
      final checked = await widget.gateway.previewSettings(request);
      if (!mounted || epoch != token) return;
      if (checked.previewDigest != p.previewDigest) {
        changed = true;
        return;
      }
      _confirmedPreviews[bound] = p;
      Navigator.pop(context, bound);
    } catch (e) {
      if (mounted && epoch == token) error = failure(e);
    } finally {
      if (mounted && epoch == token) setState(() => checking = false);
    }
  }

  Widget _actions() {
    final d = draft;
    final failure = conflicts.firstOrNull;
    final valid =
        !busy &&
        !changed &&
        !checking &&
        failure == null &&
        error == null &&
        preview?.valid == true;
    final colors = Theme.of(context).colorScheme;
    String? status = error ?? notice;
    if (d?.uncertain != null) {
      status = '保存结果未知。按原编号重试不会重复保存。';
    } else if (changed) {
      status = '配置已更新。修改已保留，请重新核对。';
    } else if (failure != null) {
      status =
          '${roleLabel(failure["role"])} · ${fieldLabel(failure["field"])} · ${failure["message"]}';
    }
    final warn =
        error != null || changed || failure != null || d?.uncertain != null;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (status != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(
                status,
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: warn ? colors.error : colors.primary),
              ),
            ),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            runSpacing: 4,
            children: [
              if (d?.uncertain case final SettingsChange pending)
                FilledButton(
                  onPressed: busy
                      ? null
                      : () => _write(pending.action, retry: pending),
                  child: const Text('按原编号重试'),
                )
              else if (changed || error != null)
                FilledButton(
                  onPressed: busy ? null : _refresh,
                  child: Text(changed && !temporary ? '核对差异' : '刷新预览'),
                )
              else if (d != null) ...[
                if (failure != null && failure['role'] != role.name)
                  TextButton(
                    onPressed: () =>
                        setState(() => role = ModelRole.parse(failure['role'])),
                    child: const Text('定位冲突'),
                  ),
                if (temporary && d.fields.values.any((v) => v.isNotEmpty))
                  TextButton(
                    onPressed: valid ? _savePreset : null,
                    child: const Text('另存为方案'),
                  ),
                if (temporary)
                  FilledButton(
                    onPressed: valid ? _confirmPreview : null,
                    child: const Text('使用本次设置'),
                  )
                else if (workScope)
                  FilledButton(
                    onPressed: valid && d.dirty
                        ? () => _write('setWork')
                        : null,
                    child: const Text('保存作品覆盖'),
                  )
                else ...[
                  if (d.version.id != catalog!.selected.id && !d.dirty)
                    FilledButton(
                      onPressed: valid
                          ? () async {
                              final restore =
                                  d.version.data['createdAt'] <
                                  catalog!.selected.data['createdAt'];
                              final label = restore ? '恢复此版本' : '启用此版本';
                              if (await _confirm(
                                    '$label？',
                                    '工作区将使用「${d.version.data["name"]}」。新任务会继承此方案，已有任务保持原设置。',
                                    label,
                                  ) &&
                                  mounted) {
                                await _write(restore ? 'restore' : 'activate');
                              }
                            }
                          : null,
                      child: Text(
                        d.version.data['createdAt'] <
                                catalog!.selected.data['createdAt']
                            ? '恢复此版本'
                            : '启用此版本',
                      ),
                    )
                  else
                    FilledButton(
                      onPressed: valid && d.dirty && d.name.trim().isNotEmpty
                          ? () => _write('save')
                          : null,
                      child: const Text('保存新版本'),
                    ),
                ],
              ],
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final c = catalog?.data;
    final d = draft;
    final compact = MediaQuery.sizeOf(context).width < 680;
    final header = temporary ? '本次参数预览' : '模型设置';
    final mode = switch (c?['mode']) {
      'fixture' => '演示模式',
      'offline' => '离线模式',
      'configured' => '已配置模型',
      _ => '正在连接',
    };
    return PopScope(
      canPop: !saving,
      child: Dialog(
        insetPadding: EdgeInsets.all(compact ? 8 : 24),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 890, maxHeight: 800),
          child: LayoutBuilder(
            builder: (context, box) {
              return Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 10, 8, 10),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Wrap(
                                spacing: 8,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  Text(
                                    header,
                                    style: theme.textTheme.titleLarge,
                                  ),
                                  DecoratedBox(
                                    decoration: BoxDecoration(
                                      color: colors.tertiaryContainer,
                                      borderRadius: BorderRadius.circular(9),
                                    ),
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 3,
                                      ),
                                      child: Text(
                                        mode,
                                        style: theme.textTheme.labelMedium
                                            ?.copyWith(
                                              color: colors.onTertiaryContainer,
                                            ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              Text(
                                [
                                  if (widget.work != null)
                                    widget.title ?? widget.work!,
                                  if (c != null) '配置 r${c["configRevision"]}',
                                  if (temporary)
                                    '仅本次'
                                  else if (d?.dirty == true)
                                    '草稿未保存',
                                ].join(' · '),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodySmall,
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          onPressed: busy || d?.uncertain != null
                              ? null
                              : _refresh,
                          tooltip: '刷新配置',
                          icon: const Icon(Icons.refresh),
                        ),
                        IconButton(
                          onPressed: saving
                              ? null
                              : () => Navigator.pop(context),
                          tooltip: '关闭',
                          icon: const Icon(Icons.close),
                        ),
                      ],
                    ),
                  ),
                  if (busy || checking)
                    const LinearProgressIndicator(minHeight: 2)
                  else
                    const Divider(height: 2),
                  Expanded(
                    child: d == null
                        ? Center(child: Text(busy ? '正在读取方案…' : '未读取到配置'))
                        : AbsorbPointer(
                            absorbing: busy || d.uncertain != null,
                            child: _body(box.maxWidth >= 680),
                          ),
                  ),
                  const Divider(height: 1),
                  _actions(),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}
