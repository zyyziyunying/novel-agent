import 'dart:convert';
import 'dart:io';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import 'support/library_commands.dart';

// Synthetic capabilities only. These values do not enable any SDK options.
const flash = 'deepseek-flash', other = 'test-model';
List<ModelCapability> capabilities() => [
  for (final model in [flash, other])
    for (final thinking in ThinkingMode.values)
      ModelCapability.fromJson({
        'provider': 'deepseek',
        'model': model,
        'thinking': thinking.name,
        'temperatureAllowed': thinking == ThinkingMode.off,
        'topPMin': model == other
            ? (thinking == ThinkingMode.off ? 0 : null)
            : (thinking == ThinkingMode.off ? null : 0.95),
        'maxOutputTokens': 10000,
        'timeoutMs': 120000,
        'version': 'mock-1',
        'evidence': 'mock',
        'interface': 'test',
        'adapter': 'fixture',
      }),
];

Json one(String role, Json fields) => {
  'roles': {role: fields},
};
SettingsPreviewRequest request({
  String? work,
  Json? temporary,
  String kind = 'settings',
}) => SettingsPreviewRequest.fromJson({
  'kind': kind,
  'work': ?work,
  'temporary': ?temporary,
});

SettingsChange change(ModelSettings s, String action, Json fields) =>
    SettingsChange.fromJson({
      'requestId': 'req-${s.revision}',
      'expectedConfigRevision': s.revision,
      'action': action,
      ...fields,
    });
ModelSettings save(ModelSettings s, String id, Json overrides) => s.apply(
  change(s, 'save', {
    'profile': 'draft',
    'name': '渡口方案',
    'overrides': overrides,
    'parent': s.active.id,
  }),
  versionId: id,
  createdAt: 1000 + s.revision,
);
ModelSettings activate(ModelSettings s, String id) =>
    s.apply(change(s, 'activate', {'version': id}));
ModelSettings setWork(ModelSettings s, String work, Json overrides) =>
    s.apply(change(s, 'setWork', {'work': work, 'overrides': overrides}));
RoleSnapshot snapshot(
  ModelSettings s, {
  String? work,
  Json? temporary,
  String role = 'write',
}) => s
    .preview(request(work: work, temporary: temporary))
    .roles
    .singleWhere((v) => v.role.name == role);
Json copy(Object value) => jsonDecode(jsonEncode(value)) as Json;

void main() {
  late ModelSettings base;
  setUp(() => base = ModelSettings(capabilities: capabilities()));
  test('启动环境只保留模型别名和运行模式，演示优先且不泄漏凭证', () {
    const env = {
      'DEEPSEEK_MODEL': 'existing-model',
      'DEEPSEEK_API_KEY': 'test-sentinel',
    };
    for (final fixture in [false, true]) {
      final s = ModelSettings.fromEnvironment(env, fixture: fixture);
      final catalog = s.read(SettingsQuery.fromJson(<String, dynamic>{}));
      expect(catalog.data['mode'], fixture ? 'fixture' : 'configured');
      expect(snapshot(s).parameters.values['model'], 'existing-model');
      expect(
        jsonEncode([catalog, s.preview(request())]),
        isNot(contains('test-sentinel')),
      );
    }
    final offline = ModelSettings.fromEnvironment({'DEEPSEEK_API_KEY': ' '});
    expect(
      offline.read(SettingsQuery.fromJson(<String, dynamic>{})).data['mode'],
      'offline',
    );
    expect(snapshot(offline).parameters.values['model'], flash);
  });

  test('能力证据不足、重复、规则无效均不准启用', () {
    final entries = capabilities();
    final high = entries.firstWhere(
      (c) => c.key == ('deepseek', flash, 'high'),
    );
    for (final level in ['documented', 'sdk']) {
      final restricted = ModelSettings(
        capabilities: [
          entries.first,
          ModelCapability.fromJson({...high.data, 'evidence': level}),
        ],
      );
      final p = restricted.preview(
        request(temporary: one('plan', {'thinking': 'high'})),
      );
      expect(p.conflicts.single.data['code'], 'unverifiedMode');
    }
    expect(
      () => ModelSettings(capabilities: [high, high]),
      throwsFormatException,
    );
    for (final fields in <Json>[
      {'temperatureAllowed': true},
      {'headers': {}},
      {'evidence': 'unknown'},
      {'topPMin': -1},
      {'timeoutMs': 0},
      {'maxOutputTokens': 1.5},
    ]) {
      expect(
        () => ModelCapability.fromJson({...high.data, ...fields}),
        throwsFormatException,
      );
    }
  });

  test('拒绝冒用角色、停用项或采样发送策略的预览，配置冲突可往返', () {
    final p = base.preview(request(kind: 'plan', work: 'A'));
    for (final fields in <Json>[
      {'role': 'style'},
      {
        'samplingPolicy': {'temperature': 'send', 'topP': 'omit'},
      },
      {
        'disabled': {
          'model': {'requested': 1, 'reason': 'x'},
        },
      },
      {
        'sources': {...p.roles.single.data['sources'] as Json, 'model': 'task'},
      },
      {
        'parameters': {
          ...p.roles.single.parameters.values,
          'temperature': null,
        },
      },
    ]) {
      expect(
        () => SettingsPreview.fromJson({
          ...p.data,
          'roles': [
            {...p.roles.single.data, ...fields},
          ],
        }),
        throwsFormatException,
      );
    }
    final revision = SettingsRevisionConflict(4, 'v1');
    expect(
      SettingsRevisionConflict.fromJson(copy(revision)).toJson(),
      revision.toJson(),
    );
  });
  for (final role in ModelRole.values) {
    for (final field in <Json>[
      {'provider': 'deepseek', 'model': other},
      {'thinking': 'high'},
      {'maxOutputTokens': 1234},
    ]) {
      test('${role.name} 单独调整 ${field.keys.last}，其他 11 项预览逐字段一致', () {
        final original = base.preview(request());
        final modified = base.preview(
          request(temporary: one(role.name, field)),
        );
        expect(modified.valid, isTrue);
        expect(modified.roles, hasLength(12));
        for (final (index, current) in modified.roles.indexed) {
          final old = original.roles[index];
          if (current.role != role) {
            expect(current.data, old.data);
          } else {
            expect(current.parameters.values, {
              ...old.parameters.values,
              ...field,
            });
            expect(current.parameters.digest, isNot(old.parameters.digest));
            for (final key in field.keys) {
              expect(current.data['sources'][key], 'task');
            }
          }
        }
      });
    }
  }

  test('保存、复制、启用、恢复、历史读回与独立修订冲突', () {
    final saved = save(base, '1', one('write', {'temperature': 1.1}));
    expect(saved.active.id, compatibilityVersion);
    expect(saved.revision, 1);
    expect(base.versions, hasLength(1));
    final active = activate(saved, '1');
    final active2 = activate(
      save(active, '2', one('write', {'temperature': 0.8})),
      '2',
    );
    expect(snapshot(active2).parameters.values['temperature'], 0.8);
    expect(active2.active.data['parent'], '1');
    final restore = change(active2, 'restore', {'version': '1'});
    final restored = active2.apply(restore);
    expect(restored.revision, 5);
    expect(restored.versions, hasLength(3));
    expect(snapshot(restored).parameters.values['temperature'], 1.1);
    expect(
      () => restored.apply(restore),
      throwsA(
        isA<SettingsRevisionConflict>()
            .having((e) => e.configRevision, '修订', 5)
            .having((e) => e.activeVersion, '启用', '1'),
      ),
    );
    expect(() => save(restored, '1', one('write', {})), throwsFormatException);
    expect(() => activate(restored, 'missing'), throwsFormatException);
    final query = SettingsQuery.fromJson({'version': '2', 'work': 'A'});
    final catalog = SettingsCatalog.fromJson(copy(restored.read(query)));
    expect(catalog.data['activeVersion'], '1');
    expect(catalog.selected.toJson(), active2.active.toJson());
    expect(catalog.capabilities, hasLength(8));
    expect(catalog.data['versions'][1].containsKey('overrides'), isFalse);
    expect(
      () => catalog.selected.data['overrides']['roles'].clear(),
      throwsUnsupportedError,
    );
    expect(() => restored.versions.clear(), throwsUnsupportedError);
    expect(
      snapshot(activate(restored, compatibilityVersion)).data,
      snapshot(base).data,
    );
  });

  test('甲、乙、无作品及本次任务覆盖隔离，清空、撤销、切换方案仍动态继承', () {
    final common = activate(
      save(base, '1', {
        'roles': {
          'write': {'temperature': 1.1},
          'document': {'temperature': 0.4},
        },
      }),
      '1',
    );
    final a = setWork(common, 'A', {
      'roles': {
        'write': {'temperature': 0.8},
        'document': {'temperature': 0.1},
      },
    });
    final b = setWork(a, 'B', one('write', {'temperature': null}));
    expect(snapshot(b).parameters.values['temperature'], 1.1);
    expect(snapshot(b, work: 'A').parameters.values['temperature'], 0.8);
    expect(
      snapshot(b, work: 'B').parameters.values.containsKey('temperature'),
      isFalse,
    );
    expect(snapshot(b, work: 'B').data['sources']['temperature'], 'work');
    final high = snapshot(
      b,
      work: 'A',
      temporary: one('write', {'thinking': 'high'}),
    );
    expect(high.parameters.values.containsKey('temperature'), isFalse);
    expect(high.data['disabled']['temperature']['requested'], 0.8);
    expect(high.data['sources']['temperature'], 'work');
    expect(high.data['sources']['thinking'], 'task');
    expect(high.data['samplingPolicy']['temperature'], 'omit');
    expect(snapshot(b, work: 'A').parameters.values['temperature'], 0.8);
    expect(snapshot(b, work: 'B').parameters.values['thinking'], 'off');
    final cleared = snapshot(
      b,
      work: 'A',
      temporary: one('write', {'temperature': null}),
    );
    expect(cleared.data['disabled'], isEmpty);
    expect(cleared.data['sources']['temperature'], 'task');
    expect(cleared.parameters.digest, snapshot(base).parameters.digest);
    final doc = request(kind: 'document');
    expect(b.preview(doc).roles.single.parameters.values['temperature'], 0.4);
    expect(
      b
          .preview(request(kind: 'document', work: 'A'))
          .roles
          .single
          .parameters
          .values['temperature'],
      0.1,
    );
    expect(
      b
          .preview(
            request(
              kind: 'document',
              temporary: one('document', {'temperature': null}),
            ),
          )
          .roles
          .single
          .parameters
          .values
          .containsKey('temperature'),
      isFalse,
    );
    final reset = b.apply(change(b, 'clearWork', {'work': 'A'}));
    expect(snapshot(reset, work: 'A').data, snapshot(common).data);
    final updated = activate(
      save(b, '2', one('write', {'maxOutputTokens': 2000})),
      '2',
    );
    expect(
      snapshot(updated, work: 'A').parameters.values,
      containsPair('maxOutputTokens', 2000),
    );
    expect(snapshot(updated, work: 'A').parameters.values['temperature'], 0.8);
    expect(
      snapshot(setWork(updated, 'A', one('write', {})), work: 'A').data,
      snapshot(updated).data,
    );
  });

  test('同值摘要不受字段顺序、整数表示和配置版本影响，预览与原请求绑定', () {
    final s = activate(
      save(base, 'one', one('write', {'temperature': 1.0, 'timeoutMs': 45000})),
      'one',
    );
    final t = one('write', {'timeoutMs': 45000, 'temperature': 1});
    final q = request(kind: 'write', work: 'A', temporary: t);
    final p = SettingsPreview.fromJson(copy(base.preview(q)));
    final effective = p.roles.last;
    expect(effective.parameters.digest, snapshot(s).parameters.digest);
    expect(effective.data['sources'], isNot(snapshot(s).data['sources']));
    expect(p.previewDigest, isNot(s.preview(q).previewDigest));
    final binding = GenerationSettings.fromJson(copy(p.bind(q)));
    expect(binding.data['temporary'], t);
    expect(binding.data['previewDigest'], p.previewDigest);
    expect(
      () => p.bind(request(kind: 'write', work: 'B', temporary: t)),
      throwsFormatException,
    );
    expect(
      () => p.bind(request(kind: 'write', work: 'A')),
      throwsFormatException,
    );
    final draft = SettingsPreviewRequest.fromJson({
      'kind': 'write',
      'work': 'A',
      'workDraft': t,
    });
    expect(() => base.preview(draft).bind(draft), throwsFormatException);
    final record = ModelCallRecord.fromJson({
      'bindingId': 'x',
      'snapshot': effective.data,
      'usage': {'inputTokens': 1},
    });
    expect(copy(record)['snapshot'], effective.data);
    final tampered = copy(p);
    tampered['roles'][1]['parameters']['timeoutMs'] = 20;
    expect(() => SettingsPreview.fromJson(tampered), throwsFormatException);
    expect(() => effective.data['sources'].clear(), throwsUnsupportedError);
  });

  test('单轮讨论与另发记忆任务不共享临时参数，选择与审查分开预览', () {
    final q = request(
      kind: 'discussion',
      work: 'A',
      temporary: one('discussion', {'thinking': 'max'}),
    );
    final preview = base.preview(q);
    expect(preview.roles.map((r) => r.parameters.values['thinking']), [
      'off',
      'max',
    ]);
    expect(
      base
          .preview(request(kind: 'discussion', work: 'A'))
          .roles
          .last
          .parameters
          .values['thinking'],
      'off',
    );
    expect(
      base
          .preview(request(kind: 'memory', work: 'A'))
          .roles
          .single
          .parameters
          .values['thinking'],
      'off',
    );
    final writing = base.preview(
      SettingsPreviewRequest.fromJson({
        'work': 'A',
        'kind': 'write',
        'reviews': ['continuity', 'style'],
        'temporary': {
          'roles': {
            'write': {'thinking': 'off', 'temperature': 1.1},
            'continuity': {'thinking': 'high', 'temperature': null},
            'style': {'thinking': 'low'},
          },
        },
      }),
    );
    expect(writing.roles.map((r) => r.parameters.values['thinking']), [
      'off',
      'off',
      'high',
      'low',
    ]);
    expect(writing.roles.map((r) => r.role.name), [
      'selection',
      'write',
      'continuity',
      'style',
    ]);
  });

  test('同层冲突、未知组合、服务上限和能力上限不静默纠正', () {
    for (final (fields, field) in <(Json, String)>[
      ({'thinking': 'high', 'temperature': 1}, 'temperature'),
      ({'temperature': 0.2, 'topP': 1}, 'temperature'),
      ({'provider': 'deepseek', 'model': 'unknown'}, 'model'),
      ({'topP': 0.5, 'thinking': 'low'}, 'topP'),
      ({'maxOutputTokens': 8193}, 'maxOutputTokens'),
      ({'timeoutMs': 90001}, 'timeoutMs'),
    ]) {
      final q = request(
        kind: 'write',
        work: 'A',
        temporary: one('write', fields),
      );
      final p = base.preview(q);
      expect(p.valid, isFalse);
      final c = p.conflicts.single.data;
      expect([c['role'], c['field'], c['layer']], ['write', field, 'task']);
      expect(p.roles.single.role, ModelRole.selection);
      expect(() => p.bind(q), throwsFormatException);
      expect(
        () => save(base, 'invalid', one('write', fields)),
        throwsA(isA<SettingsValidationFailure>()),
      );
    }
    final noMode = ModelSettings().preview(
      request(temporary: one('plan', {'thinking': 'high'})),
    );
    expect(noMode.conflicts.single.data['code'], 'unsupportedMode');
    final larger = ModelSettings(
      capabilities: capabilities(),
      maxOutputTokens: 20000,
      maxTimeoutMs: 180000,
    );
    final over = larger.preview(
      request(
        temporary: one('style', {
          'timeoutMs': 120001,
          'maxOutputTokens': 10001,
        }),
      ),
    );
    expect(over.conflicts.map((c) => c.data['field']), [
      'maxOutputTokens',
      'timeoutMs',
    ]);
    expect(base.revision, 0);
    expect(base.versions, hasLength(1));
  });

  test('采样边界、切换模型停用旧 topP、显式清空与切换失败原子性', () {
    final s = setWork(
      base,
      'A',
      one('write', {'model': other, 'provider': 'deepseek', 'topP': 0.8}),
    );
    final muted = snapshot(
      s,
      work: 'A',
      temporary: one('write', {'thinking': 'high'}),
    );
    expect(muted.data['disabled']['topP']['requested'], 0.8);
    expect(
      snapshot(
        s,
        work: 'A',
        temporary: one('write', {'temperature': 0}),
      ).data['disabled']['topP'],
      isNotNull,
    );
    expect(
      snapshot(
        s,
        work: 'A',
        temporary: one('write', {'topP': null}),
      ).data['disabled'],
      isEmpty,
    );
    expect(
      snapshot(
        base,
        temporary: one('plan', {'thinking': 'low', 'topP': 0.95}),
        role: 'plan',
      ).parameters.values['topP'],
      0.95,
    );
    expect(
      snapshot(
        base,
        temporary: one('write', {'temperature': 2}),
      ).parameters.values['temperature'],
      2,
    );
    final staged = save(s, 'thinking', one('write', {'thinking': 'high'}));
    expect(
      () => activate(staged, 'thinking'),
      throwsA(
        isA<SettingsValidationFailure>().having(
          (e) => e.preview.data['work'],
          '冲突作品',
          'A',
        ),
      ),
    );
    expect(staged.active.id, compatibilityVersion);
    expect(snapshot(staged, work: 'A').parameters.values['topP'], 0.8);
  });

  for (final mode in ['offline', 'fixture']) {
    test('$mode 可编辑、预览与拒绝冲突，隔离库正文、业务修订、历史回执不受影响', () async {
      final dir = Directory.systemTemp.createTempSync('s1-model-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final store = SqliteLibrary.open(dir);
      addTearDown(store.close);
      final service = LibraryService(
        store,
        model: mode == 'fixture' ? FixtureNovelModel() : null,
      );
      await service.initialize();
      await service.executeChange(createWork());
      await service.executeChange(
        command('first', 1, 'createChapter', {
          'chapterId': 'c1',
          'title': '渡口',
        }, target: CommandTarget.work('work-a')),
      );
      await service.executeChange(
        command('body', 2, 'saveChapter', {
          'chapterId': 'c1',
          'body': '林舟仍持有密封信。',
        }, target: CommandTarget.work('work-a')),
      );
      final before = (await store.load()).toJson();
      final config = ModelSettings(mode: mode);
      final edited = setWork(
        config,
        'work-a',
        one('write', {'timeoutMs': 10000}),
      );
      final query = SettingsQuery.fromJson({'work': 'work-a'});
      final catalog = edited.read(query);
      expect(catalog.data['mode'], mode);
      expect(catalog.workOverrides.roles[ModelRole.write]!['timeoutMs'], 10000);
      expect(
        snapshot(edited, work: 'work-a').parameters.values['timeoutMs'],
        10000,
      );
      expect(
        edited
            .preview(
              request(
                work: 'work-a',
                temporary: one('write', {'thinking': 'high'}),
              ),
            )
            .valid,
        isFalse,
      );
      expect(edited.read(query).data, catalog.data);
      expect(store.revision, 3);
      expect((await store.load()).toJson(), before);
      expect((await service.executeChange(createWork()))['reused'], isTrue);
    });
  }
}
