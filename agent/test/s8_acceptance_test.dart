import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import 'story_test.dart' show RecordingModel, event, plan;
import 'support/library_commands.dart';

File fixture(String relative) => File(
  '${File('pubspec.yaml').readAsStringSync().contains('name: novel_agent\n') ? '../' : ''}$relative',
);
final sample =
    jsonDecode(fixture('tool/s8/case.json').readAsStringSync()) as Json;

class _Story extends RecordingModel {
  final prompts = <Json>[];
  final abstracts = <List<String>>[];
  @override
  Future<RoleResult> performRole(String role, Json input) async {
    final result = await super.performRole(role, input);
    if (role == 'plan') {
      for (final (i, row) in result.rows.indexed) {
        final goal = sample['outline'][i];
        row['title'] = goal;
        row['outcomes'] = [goal];
      }
    }
    return result;
  }

  @override
  Future<ModelDraft> write(
    Json context,
    String instruction, {
    bool edit = false,
  }) async {
    prompts.add(context);
    return ModelDraft(
      sample['sharedTitle'],
      sample['chapters'][context['until']],
    );
  }

  @override
  Future<String> summarize(String kind, List<String> inputs) async {
    abstracts.add(inputs);
    return '$kind-摘要第${abstracts.length}项';
  }
}

void main() => acceptance();
void acceptance({bool author = false}) {
  AuthorSite? site;
  const w = 'work-a';
  late Directory dir;
  late SqliteLibrary db;
  late Database sql;
  late LibraryService service;
  late _Story model;
  var seq = 0;
  void open() {
    db =
        site?.open(onOpen: (v) => sql = v) ??
        SqliteLibrary.open(dir, onOpen: (v) => sql = v);
    service = LibraryService(db, model: model);
  }

  setUp(() async {
    if (author) site = AuthorSite.create();
    dir = author
        ? Directory('.local/${site!.token}')
        : Directory.systemTemp.createTempSync('s8-test-');
    model = _Story();
    open();
    await service.executeChange(createWork());
    model.run = (c) => [
      for (final row in sample['events'])
        if (c.body.contains(row[1]))
          event(
            row[1],
            start: c.body.indexOf(row[1]),
            subject: row[2],
            property: row[3],
            observer: row[4],
            value: row[5],
          ),
    ]..sort((a, b) => a.evidence.start.compareTo(b.evidence.start));
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });
  Future<Json> act(String op, [Json payload = const {}, String work = w]) =>
      service.executeChange(
        command(
          's8-${++seq}',
          db.revision,
          op,
          payload,
          target: CommandTarget.work(work),
        ),
      );
  Future<void> add(int n, String body, [String work = w]) async {
    await act('createChapter', {
      'chapterId': 'c$n',
      'title': sample['sharedTitle'],
    }, work);
    await act('saveChapter', {'chapterId': 'c$n', 'body': body}, work);
  }

  Future<Json> run(String kind, Json options) async {
    final q = WorkflowRequest.fromJson({
      'work': w,
      'kind': kind,
      'options': options,
      'id': 'task-${++seq}',
      'revision': db.revision,
    });
    final r = (await db.runWorkflow(q, service))['runs'].single;
    for (final s in r['steps']) {
      expect(s['status'], 'completed', reason: s['message']);
    }
    return r;
  }

  Future<void> choose(
    int n,
    String version,
    List<String> outcomes, {
    List<String> deps = const [],
    String? point,
  }) async {
    await act('savePlan', {
      ...plan(
        version,
        first: n,
        last: n,
        point: point ?? version,
        outcomes: outcomes,
      ),
      'title': outcomes.first,
      'requires': '',
      'dependencies': deps,
    });
    await act('choosePlan', {'version': version});
  }

  Json page() => db.impacts(w);
  final expected = sample['expected'] as Json;
  final edits = sample['edits'] as Json;
  final names = {for (final row in sample['events']) row[1]: row[0]};
  List<String> state(int n) => [
    for (final e in db.stateAt(w, n).values) names[e['evidence']['text']],
  ];

  String verifyQuote(Json proof) {
    final body = db.body(w, proof['chapter'], proof['version']);
    ChapterEvidence(
      start: proof['start'],
      end: proof['end'],
      text: proof['text'],
    ).verify(body);
    return body;
  }

  // An unchanged quotation can have the same proof in two different versions.
  // Resolve the extraction through the node, never through the quotation alone.
  final baseline = jsonDecode(
    fixture('tool/model_settings/baseline/v0.3.0.json').readAsStringSync(),
  );
  Json extraction(Json proof) {
    final body = verifyQuote(proof);
    final origin = db.productOrigin(w, 'memory', proof['node'])!;
    final history = db.bindingDetails(origin['binding'], work: w, inputs: true);
    final call = history['attempts'].singleWhere(
      (a) => a['seq'] == origin['seq'],
    );
    expect(call['role'], 'memory');
    expect(call['status'], 'completed');
    expect(call['target'], 'chapter-2');
    expect(call['data']['chapterId'], proof['chapter']);
    expect(call['data']['versionId'], proof['version']);
    expect(call['data']['body'], body);
    expect(history['provider'], model.name);
    final preview = SettingsPreview.fromJson(history['preview']);
    expect(preview.data['version'], compatibilityVersion);
    final memory = preview.roles.singleWhere((r) => r.role == ModelRole.memory);
    expect(memory.parameters.values, baseline['roles']['memory']['parameters']);
    return history;
  }

  void checkReplay(Json previous, Json rebuilt) {
    final old = previous['chapters'], current = rebuilt['chapters'];
    expect(rebuilt['covered'], 7);
    expect(current.first['node'], old.first['node']);
    for (var i = 2; i < 7; i++) {
      expect(current[i]['head'], old[i]['head']);
      final origin = db.productOrigin(w, 'memory', current[i]['node'])!;
      expect(origin['origin'], old[i]['node'], reason: '第 ${i + 1} 章');
      expect(origin['seq'], isNull);
    }
  }

  for (final position in ['none', 'before', 'after']) {
    test('渡口来信 · 证词 $position · 规划、接受、修改、恢复和未来试算', () async {
      await service.executeChange(createWork(db.revision, 'other'));
      await add(1, sample['otherText'], 'other');
      final batch = await run('plan', {
        'first': 1,
        'count': 10,
        'instruction': '渡口来信，调查与火灾在城南汇合',
      });
      final plans = batch['steps'].single['output']['plans'] as List;
      expect([for (final p in plans) p['title']], sample['outline']);
      expect(db.chosen(w, 1), isEmpty);
      for (final p in plans) {
        if ([8, 10].contains(p['first'])) continue;
        await act('choosePlan', {'version': p['version']});
      }
      await choose(8, 'meet', ['相遇'], point: plans[7]['point']);
      await choose(
        10,
        'fight',
        ['争执'],
        deps: ['meet'],
        point: plans[9]['point'],
      );
      await choose(25, 'hint', ['伪造线索']);
      await choose(28, 'help', ['协助者']);
      await choose(30, 'dead', ['死亡', '主角相信死亡'], point: 'teacher');
      await choose(35, 'revenge', ['复仇'], deps: ['dead']);
      await choose(60, 'return', ['铜鱼伏笔回收'], deps: ['dead']);
      await choose(100, 'end', ['渡口重逢']);
      final original = List<String>.from(sample['chapters']);
      if (position == 'before') {
        original[2] = '${edits['witness']}${original[2]}';
      }
      if (position == 'after') {
        original[2] = '${original[2]}${edits['witness']}';
      }
      for (var n = 1; n <= 7; n++) {
        if (n <= 2 || n == 3 && position == 'none') {
          final candidate = await run('write', {
            'instruction': '展开本章',
            'reviews': ['continuity', 'style'],
          });
          expect(db.covered(w), n - 1);
          expect(candidate['candidate'], original[n - 1]);
          await act('acceptProposal', {'proposalId': candidate['proposal']});
        } else {
          await add(n, original[n - 1]);
        }
        await run('memory', {});
        if (n == 3) {
          final tree = SummaryScope.parse(db.summaries(w));
          for (final entry in tree.values) {
            await db.derive({
              'kind': 'summary',
              'work': w,
              'source': entry.source,
              'until': null,
            }, model);
          }
          final prior = model.abstracts.length;
          await db.derive({
            'kind': 'blurb',
            'work': w,
            'source': tree.values.last.source,
            'until': null,
          }, model);
          expect(model.abstracts.last, ['book-摘要第$prior项']);
        }
      }
      expect(state(2), unorderedEquals(expected['originalAtTwo']));
      expect(jsonEncode(model.prompts), isNot(contains(sample['otherText'])));
      final evidence = {for (final p in page()['events']) names[p['text']]: p};
      if (position != 'none') {
        final witness = evidence['证词'], retelling = evidence['转述'];
        expect(verifyQuote(witness), original[2]);
        expect(verifyQuote(retelling), original[2]);
        expect(witness['end'] <= retelling['start'], position == 'before');
      }
      for (final row in sample['edges']) {
        final source = evidence[row[0]];
        await act('addCondition', {
          'target': row[1].startsWith('plan:')
              ? row[1]
              : evidence[row[1]]['anchor'],
          'source': source[row[2] == 'via' ? 'proof' : 'fact'],
          'type': 'cause',
          'mode': row[2],
        });
      }
      final death = (page()['plans'] as List).firstWhere(
        (p) => p['version'] == 'dead',
      );
      await act('addCondition', {
        'target': 'plan:revenge',
        'source': death['outcomes'].last['id'],
        'type': 'cause',
        'mode': 'outcome',
      });
      for (final c in page()['chapters']) {
        await act('verifyDependencies', {'node': c['node']});
      }
      final chapter = evidence['读信']['chapter'];
      final version = evidence['读信']['version'];
      final prior = (await db.load()).work(w).currentHeads;
      final initial = page();
      final originalCall = extraction(evidence['读信']);
      model.calls.clear();
      await act('saveChapter', {
        'chapterId': chapter,
        'body': edits['whitespace'],
      });
      expect(model.calls, isEmpty);
      await act('rebuildMemory');
      final whitespace = page();
      checkReplay(initial, whitespace);
      expect(whitespace['reviews'], isEmpty);
      expect(state(2), unorderedEquals(expected['originalAtTwo']));
      expect(model.calls.map((e) => e.number), [2]);
      model.calls.clear();
      if (author) {
        await db.author(
          AuthorRequest.fromJson({
            'id': 'sealed',
            'work': w,
            'op': 'start',
            'revision': db.revision,
            'chapter': chapter,
            'version': (await db.load()).work(w).currentHeads[chapter],
            'start': 0,
            'end': edits['whitespace'].length,
            'text': '改成明日再拆信，保留火灾。',
          }),
        );
        final draft = db.authorView(w)['goals'].single['drafts'].single;
        final reg = await db.author(
          AuthorRequest.fromJson({
            'id': 'register',
            'work': w,
            'op': 'register',
            'revision': db.revision,
            'control': 1,
            'round': 1,
            'root': 'sealed',
            'draft': draft['id'],
          }),
        );
        expect(db.covered(w), 7);
        await act('acceptProposal', {'proposalId': reg['proposal']});
      } else {
        await act('saveChapter', {
          'chapterId': chapter,
          'body': edits['sealed'],
        });
      }
      expect(db.covered(w), 1);
      expect(model.calls, isEmpty);
      await act('rebuildMemory');
      expect(model.calls.map((e) => e.number), [2]);
      expect(state(2), unorderedEquals(expected['sealedAtTwo']));
      final changed = page();
      checkReplay(whitespace, changed);
      expect(changed['chapters'][1]['head'], isNot(version));
      expect([
        for (final r in changed['reviews']) r['number'],
      ], expected[position]);
      expect(
        [for (final r in changed['reviews']) names[r['event']['text']]],
        [
          if (position != 'before') ...['转述', '调查', '跟踪'],
          '笔迹',
        ],
      );
      expect([
        for (final p in changed['plans'])
          if (p['status'] == 'missing') p['first'],
      ], position == 'before' ? [] : expected['missingPlans']);
      for (final r in changed['reviews']) {
        expect(
          expected['unaffected'],
          isNot(contains(names[r['event']['text']])),
        );
        expect(r['checks'].first['paths'], isNotEmpty);
      }
      expect(state(7), containsAll(expected['unaffected']));
      db.close();
      open();
      expect(page(), changed);
      final pen = changed['reviews'].singleWhere((r) => r['number'] == 7);
      final check = pen['checks'].single;
      expect(verifyQuote(pen['event']), original[6]);
      expect(check['mode'], 'via');
      expect(check['status'], 'missing');
      expect(pen['event']['text'], evidence['笔迹']['text']);
      expect(pen['event']['version'], evidence['笔迹']['version']);
      final change = changed['changes'].first;
      final removed = change['result']['removed'].single;
      expect(removed['proof'], evidence['读信']['proof']);
      expect(check['paths'], [
        [removed['proof'], evidence['笔迹']['anchor']],
      ]);
      expect(removed['version'], whitespace['chapters'][1]['head']);
      expect(removed['version'], isNot(version));
      expect(change['beforeVersion'], removed['version']);
      expect(change['afterVersion'], changed['chapters'][1]['head']);
      expect(db.body(w, chapter, removed['version']), edits['whitespace']);
      final removedCall = extraction(removed);
      expect(removedCall['id'], isNot(originalCall['id']));
      expect(extraction(evidence['读信']), originalCall);
      await act('restoreVersion', {'chapterId': chapter, 'versionId': version});
      expect((await db.load()).work(w).currentHeads, prior);
      final restored = page();
      expect(restored['covered'], 7);
      expect(db.body(w, chapter, version), original[1]);
      expect(db.body(w, chapter, change['afterVersion']), edits['sealed']);
      expect(restored['events'], initial['events']);
      expect(state(2), unorderedEquals(expected['originalAtTwo']));
      expect(
        restored['reviews'].map((r) => r['id']),
        changed['reviews'].map((r) => r['id']),
      );
      expect(extraction(removed), removedCall);
      await expectLater(
        act('proposeChapter', {'instruction': '继续'}),
        throwsA(
          isA<LibraryFailure>().having(
            (e) => e.code,
            'code',
            'review_required',
          ),
        ),
      );
      for (final r in page()['reviews']) {
        await act('resolveImpact', {'id': r['id'], 'reason': '已恢复原稿并核对引文'});
      }
      for (final c in page()['chapters']) {
        if (c['review'] == 1) {
          await act('confirmReview', {
            'chapterId': prior.keys.elementAt(c['number'] - 1),
          });
        }
      }
      await act('savePlan', {
        ...plan(
          'fake',
          point: 'teacher',
          first: 30,
          last: 30,
          outcomes: ['假死', '主角相信死亡'],
        ),
        'title': expected['reveal'],
        'dependencies': ['hint', 'help'],
      });
      final beforeTrial = page();
      expect(beforeTrial['reviews'], isEmpty);
      expect(beforeTrial['blockers'], isEmpty);
      final priorWork = (await db.load()).work(w);
      final trial = db.impacts(w, trial: 'fake');
      expect([for (final p in trial['related']) p['first']], expected['trial']);
      expect(trial['related'][3]['status'], 'planned');
      expect(trial['related'][4]['status'], 'missing');
      expect(
        trial['related'][4]['checks'].any(
          (c) => c['support']?['text'] == '封蜡上压着半枚铜鱼',
        ),
        isTrue,
      );
      expect(page(), beforeTrial);
      expect((await db.load()).work(w).toJson(), priorWork.toJson());
      final next = await run('write', {'instruction': '展开相遇', 'reviews': []});
      expect(jsonEncode(model.prompts.last), isNot(contains('假死')));
      expect(model.prompts.last['until'], 7);
      expect(
        model.prompts.last['memory']['id'],
        initial['chapters'].last['node'],
      );
      await act('rejectProposal', {'proposalId': next['proposal']});
      final view = await db.load();
      expect(view.work(w).currentHeads, prior);
      expect(view.work(w).toJson()['chapters'], priorWork.toJson()['chapters']);
      expect(page()['events'], initial['events']);
      expect(page()['reviews'], isEmpty);
      expect(view.work('other').chapters.single.body, sample['otherText']);
    });
  }

  test('首个验证闭环 · 带来源的资料、两次接受、首章改线、续写与撤销', () async {
    await service.executeChange(createLibrary(db.revision));
    await service.executeChange(
      saveDocument(db.revision, body: '林舟住在渡口，城北常有商队。'),
    );
    await act('setKnowledgeLinks', {
      'links': [
        {
          'libraryId': 'library-a',
          'versions': {'doc-a': 'v1'},
        },
      ],
    });
    for (var n = 1; n <= 2; n++) {
      final draft = await run('write', {'instruction': '写来信', 'reviews': []});
      expect(jsonEncode(model.prompts.last), contains('林舟住在渡口'));
      await act('acceptProposal', {'proposalId': draft['proposal']});
      await run('memory', {});
    }
    final original = (await db.load()).work(w).currentHeads;
    final first = original.keys.first;
    expect(state(2), contains('铜鱼'));
    await act('saveChapter', {'chapterId': first, 'body': '林舟在渡口收下密封的信。'});
    expect(db.covered(w), 0);
    await act('rebuildMemory');
    expect(state(2), isNot(contains('铜鱼')));
    for (final r in page()['reviews']) {
      await act('resolveImpact', {'id': r['id'], 'reason': '第 2 章读信不依赖印记'});
    }
    for (final c in page()['chapters']) {
      if (c['review'] == 1) {
        await act('confirmReview', {
          'chapterId': original.keys.elementAt(c['number'] - 1),
        });
      }
    }
    final next = await run('write', {'instruction': '续写', 'reviews': []});
    final prompt = jsonEncode(model.prompts.last);
    expect(prompt, contains('陈默'));
    expect(prompt, isNot(contains('铜鱼')));
    await act('rejectProposal', {'proposalId': next['proposal']});
    await act('restoreVersion', {
      'chapterId': first,
      'versionId': original[first],
    });
    if (db.covered(w) < 2) {
      await act('rebuildMemory');
    }
    expect((await db.load()).work(w).currentHeads, original);
    expect(state(2), unorderedEquals(expected['originalAtTwo']));
  });

  if (author) return;
  test('双审查之间强杀进程，切换同名章节作品与方案后仅重试文笔，不重复生成提案', () async {
    await add(1, sample['chapters'].first);
    await act('rebuildMemory');
    final original = (await db.load()).work(w);
    final memory = db.stateAt(w, 1);
    final script = fixture('agent/test/support/crash_review.dart');
    db.close();
    late ProcessResult child;
    try {
      child = await Process.run(Platform.resolvedExecutable, [
        '--disable-dart-dev',
        '--packages=${(await Isolate.packageConfig)!.toFilePath()}',
        script.path,
        dir.path,
      ], includeParentEnvironment: false);
    } finally {
      open();
    }
    expect(
      child.exitCode,
      -ProcessSignal.sigkill.signalNumber,
      reason: child.stderr,
    );
    expect(child.stdout, contains('style-pending'));
    final task = db.workflows(w, task: 'draft')['runs'].single;
    expect(
      [for (final step in task['steps']) step['status']],
      ['completed', 'completed', 'interrupted'],
    );
    final binding = task['binding'] as Json;
    final prior = binding['attempts'] as List;
    expect(prior.map((a) => a['role']), ['write', 'continuity', 'style']);
    expect(prior.last['status'], 'interrupted');
    expect(binding['preview']['version'], compatibilityVersion);
    final style = (binding['preview']['roles'] as List).singleWhere(
      (r) => r['role'] == 'style',
    );
    expect(style['parameters']['thinking'], 'off');

    // The second work has a chapter with the same ID and title. Change the
    // active workspace profile while the original reviews are interrupted.
    await service.executeChange(createWork(db.revision, 'other'));
    await add(1, sample['otherText'], 'other');
    final before = await db.load();
    final saved = db.changeSettings(
      SettingsChange.fromJson({
        'requestId': 'save-style',
        'action': 'save',
        'expectedConfigRevision': 0,
        'profile': 'new-style',
        'name': '新文笔方案',
        'parent': compatibilityVersion,
        'overrides': {
          'roles': {
            'style': {'thinking': 'high'},
          },
        },
      }),
      model,
    );
    db.changeSettings(
      SettingsChange.fromJson({
        'requestId': 'activate-style',
        'action': 'activate',
        'expectedConfigRevision': 1,
        'version': saved.selected.id,
      }),
      model,
    );
    final current = db.previewSettings(
      SettingsPreviewRequest.fromJson({'kind': 'style', 'work': 'other'}),
      model,
    );
    expect(current.roles.single.parameters.values['thinking'], 'high');
    expect(
      () => db.bindingDetails(binding['id'], work: 'other'),
      throwsA(
        isA<LibraryFailure>().having((e) => e.code, 'code', 'target_missing'),
      ),
    );
    final replay = WorkflowRequest.fromJson(task['request']);
    expect((await db.runWorkflow(replay, service))['runs'].single, task);
    final id = task['proposal'];
    final request = WorkflowRequest.fromJson({
      'work': w,
      'kind': 'resume',
      'options': <String, dynamic>{},
      'id': 'draft',
      'revision': db.revision,
    });
    for (var retry = 0; retry < 2; retry++) {
      final done = (await db.runWorkflow(request, service))['runs'].single;
      expect([
        for (final step in done['steps']) step['status'],
      ], everyElement('completed'));
      expect([for (final step in done['steps']) step['attempts']], [1, 1, 2]);
      expect(done['proposal'], id);
      expect(done['binding']['id'], binding['id']);
      expect(done['binding']['preview'], binding['preview']);
      final attempts = done['binding']['attempts'] as List;
      expect(attempts.take(prior.length), prior);
      expect(attempts, hasLength(prior.length + 1));
      expect(attempts.last['role'], 'style');
      expect(attempts.last['status'], 'completed');
      expect(attempts.last['input'], prior.last['input']);
      expect(jsonEncode(done), isNot(contains(sample['otherText'])));
    }
    expect(model.prompts, isEmpty);
    expect((await db.load()).toJson(), before.toJson());
    expect(before.work(w).proposals.single.proposal.id, id);
    await act('rejectProposal', {'proposalId': id});
    final after = await db.load();
    expect(
      after.work(w).chapters.single.toJson(),
      original.chapters.single.toJson(),
    );
    expect(db.covered(w), 1);
    expect(db.stateAt(w, 1), memory);
    expect(after.work('other').toJson(), before.work('other').toJson());
  });

  test('演示模型从第二章起草时标题不携带固定的第三章编号', () async {
    final draft = await FixtureNovelModel().write({
      'until': 1,
      'acceptedChapters': [
        {'body': '来客敲门。'},
      ],
    }, '查信');
    expect(draft.title, '邮戳');
  });

  test('持有物投影升级后拒绝旧依据提案，正文版本保留', () async {
    await add(1, '林舟拿起木牌。');
    model.run = (c) => [
      event('林舟拿起木牌', subject: '林舟', property: '持有物', value: '木牌'),
    ];
    await act('rebuildMemory');
    await act('proposeChapter', {'instruction': '续写'});
    final work = (await db.load()).work(w);
    sql.execute('DROP TABLE inventory_projection');
    db.close();
    open();
    await expectLater(
      act('acceptProposal', {'proposalId': work.proposals.single.proposal.id}),
      throwsA(
        isA<LibraryFailure>().having((e) => e.code, 'code', 'version_conflict'),
      ),
    );
    expect((await db.load()).work(w).currentHeads, work.currentHeads);
  });

  test('真实响应离线回放 · 旧木牌和密封信可同时持有，位置仍为单值', () async {
    final log = fixture(
      'docs/research/runs/2026-12-28-s8/live.jsonl',
    ).readAsLinesSync().map(jsonDecode).toList();
    final events = log.last['events'] as List;
    final text = jsonDecode(
      log
          .singleWhere((r) => r['response'] == 5)['choices']
          .single['message']['content'],
    )['body'];
    final bodies = [
      sample['chapters'][0],
      edits['sealed'],
      text,
      for (var i = 4; i <= 10; i++) '夜深了。',
      '木牌已交还。',
    ];
    for (final (i, body) in bodies.indexed) {
      await add(i + 1, body);
    }
    model.run = (c) => [
      for (final p in events.where((p) => p['number'] == c.number))
        Occurrence.fromJson(
          {
              ...jsonDecode(
                    log
                        .singleWhere(
                          (r) =>
                              r['response'] == (c.number == 3 ? 8 : c.number),
                        )['choices']
                        .single['message']['content'],
                  )['events'][p['event']]
                  as Json,
            }
            ..remove('quote')
            ..remove('ordinal')
            ..['observer'] = null
            ..['dependencies'] = []
            ..['evidence'] = {
              'text': p['text'],
              'start': p['start'],
              'end': p['end'],
            },
        ),
      if (c.number == 11)
        event(
          '木牌已交还',
          subject: '林舟',
          property: '持有物',
          value: '旧木牌',
          operation: 'remove',
        ),
    ];
    await act('rebuildMemory');
    List<String> inventory(int n) => [
      for (final v in db.stateAt(w, n).values)
        if (v['property'] == '持有物') v['value'],
    ];
    expect(inventory(3), unorderedEquals(['旧木牌', '密封的信']));
    expect(inventory(10), unorderedEquals(['旧木牌', '密封的信']));
    expect(inventory(11), ['密封的信']);
    expect(
      db
          .stateAt(w, 3)
          .values
          .where((v) => v['property'] == '位置')
          .single['value'],
      '船上',
    );
    await choose(12, 'letter', ['验信']);
    await choose(12, 'pass', ['验牌']);
    for (final pair in [('密封的信', 'letter'), ('旧木牌', 'pass')]) {
      final item = (page()['events'] as List).firstWhere(
        (e) => e['label'].endsWith(pair.$1),
      );
      await act('addCondition', {
        'target': 'plan:${pair.$2}',
        'source': item['fact'],
        'mode': 'present',
        'type': 'ownership',
      });
    }
    expect(db.nextBlockers(w).single, contains('验牌'));
    // Recreate an S7 checkpoint and evidence slots, then open it twice.
    sql.execute('DROP TABLE inventory_projection');
    sql.execute("UPDATE nodes SET checkpoint='{}' WHERE number=10");
    sql.execute(
      r'''UPDATE impact_proofs SET data=json_set(data,'$.slot',?) WHERE instr(data,'持有物')>0''',
      [
        jsonEncode(['林舟', '持有物', null]),
      ],
    );
    for (var i = 0; i < 2; i++) {
      db.close();
      open();
      expect(inventory(10), unorderedEquals(['旧木牌', '密封的信']));
      expect(db.stateAt(w, 11), db.stateAt(w, 11, fromStart: true));
      expect(db.nextBlockers(w).single, contains('验牌'));
    }
    expect(sql.select('PRAGMA foreign_key_check'), isEmpty);
  });
}
