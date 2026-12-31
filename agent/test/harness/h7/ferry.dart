// Only synthetic material. Each case gets a new work and its own run files.
import 'dart:convert';
import 'dart:io';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_agent/src/harness/protocol.dart' show digest;
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../../tool/h7_baseline.dart' show seedBook;
import '../../../tool/h7_retrieval_fixture.dart' show book, setBody, historical;
import '../../story_test.dart' show RecordingModel, event;
import '../../support/library_commands.dart';
import '../h2/scenario.dart' show spawn, waitFor;

const archive = 'docs/research/runs/2026-12-31-h75';
Json fileJson(String path) => jsonDecode(File(path).readAsStringSync());
void check(bool ok, String label) {
  if (!ok) throw StateError(label);
}

Future<void> refused(Future<Json> Function() action, String code) async {
  try {
    await action();
  } on LibraryFailure catch (e) {
    check(e.code == code, 'expected $code, got ${e.code}');
    return;
  }
  throw StateError('missing rejection $code');
}

class Ferry {
  Ferry(this.cases, this.s8, this.branch);
  final Json cases, s8, branch;
  final site = AuthorSite.create(checkpoints: true);
  final model = RecordingModel();
  final inputs = <Json>[];
  String get scenario => branch['id'];
  bool get timeline => ['none', 'before', 'after'].contains(scenario);
  late SqliteLibrary db;
  late Database sql;
  int serial = 0;
  late Json Function(Json) decide;
  void open() {
    db = site.open(
      onOpen: (d) => sql = d,
      fixture: (j) async {
        check(
          !jsonEncode(j).contains(cases['private']),
          'private letter exposed',
        );
        inputs.add(j);
        return decide(j);
      },
    );
  }

  void restart() {
    final n = inputs.length;
    db.close();
    open();
    db.authorView(book);
    check(inputs.length == n, 'auto dispatch');
  }

  Future<Json> act(String op, [Json payload = const {}]) =>
      LibraryService(db, model: model).executeChange(
        command(
          'op-${++serial}',
          db.revision,
          op,
          payload,
          target: CommandTarget.work(book),
        ),
      );
  AuthorRequest request(String id, {String? observer}) =>
      AuthorRequest.fromJson({
        'op': 'start',
        'work': book,
        'revision': db.revision,
        'id': id,
        'chapter': 'c101',
        'version': 'v101',
        'start': cases['selection'][0],
        'end': cases['selection'][1],
        'text': cases['question'],
        'observer': ?observer,
        'grants': ['read', 'memory', 'delegate', 'edit'],
      });
  Future<Json> control(String root, String op, [Json fields = const {}]) =>
      db.author(
        AuthorRequest.fromJson({
          'work': book,
          'id': 'ctrl-${++serial}',
          'op': op,
          'revision': db.revision,
          'root': root,
          'control': 1,
          ...fields,
        }),
      );
  CheckpointRef ref(String id) => CheckpointRef(book, id, id);
  Json status([String id = 'g']) => db.checkpointStatus(ref(id));
  Json goal([String id = 'g']) =>
      db.authorView(book)['goals'].singleWhere((v) => v['id'] == id);
  Future<Json> step({String id = 'g', String run = 'lead', String? reply}) =>
      db.stepCheckpoint(
        ref(id),
        token: status(id)['token'],
        run: run,
        reply: reply,
      );
  Json recover([String id = 'g']) => db.restoreCheckpoint(
    ref(id),
    request: 'recover-$id',
    token: status(id)['token'],
  );
  Future<Json> register(String id) => control(id, 'register', {
    'round': 1,
    'draft': goal(id)['drafts'].single['id'],
  });

  void seed() {
    seedBook(sql, 101);
    setBody(sql, 101, cases['original']);
    if (timeline) {
      for (var n = 1; n <= 7; n++) {
        final String body = s8['chapters'][n - 1],
            witness = s8['edits']['witness'];
        setBody(
          sql,
          n,
          n != 3
              ? body
              : switch (scenario) {
                  'before' => '$witness$body',
                  'after' => '$body$witness',
                  _ => body,
                },
        );
      }
      model.run = (c) => [
        for (final row in s8['events'])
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
      return;
    }
    String padded(String value) => ('${'潮' * 300}$value').padRight(900, '雨');
    setBody(
      sql,
      2,
      padded(scenario == 'omitted' ? '船夫没有说话。' : cases['testimony']),
    );
    setBody(sql, 3, '林舟向阿岚转述了听说的名字。');
    for (var n = 4; n <= 10; n++) {
      setBody(sql, n, padded('第$n幅画上的陈默只是同名。传言他亲眼读过信中笔迹，未获证实。'));
    }
    setBody(sql, 11, cases['private']);
    model.run = (c) => switch (c.number) {
      2 => [
        event(
          cases['testimony'],
          start: 300,
          subject: '陈默',
          property: '姓名',
          observer: '林舟',
          value: '只听说过名字',
        ),
      ],
      11 => [
        event(cases['private'], subject: '私信', property: '暗号', observer: '船夫'),
      ],
      _ => [],
    };
  }

  Future<Json> start(String id, {bool all = false}) async {
    final q = request(id, observer: branch['observer']);
    if (branch['grant'] == 'H5') {
      check(
        db.locateHistory(q, HistoryQuery('陈默')).status == HistoryStatus.denied,
        'implicit scope',
      );
      await db.author(q);
      return {'locations': []};
    }
    final memory = branch['grant'] == 'memory';
    final page = db.locateHistory(
      q,
      HistoryQuery(
        scenario == 'private' ? '私信' : '陈默',
        subject: '陈默',
        property: timeline
            ? '读到'
            : memory
            ? '姓名'
            : '船夫',
      ),
      scope: historical(
        kind: memory ? HistoryKind.memory : HistoryKind.prose,
        aliases: const {},
      ),
    );
    if (scenario == 'private') {
      check(page.status == HistoryStatus.noMatch, 'private match');
      return page.view;
    }
    check(page.status == HistoryStatus.ok, 'no candidate $scenario');
    final chosen = page.select(
      all ? List.generate(page.locations.length, (i) => i) : [0],
    );
    await db.author(q, history: chosen);
    return page.view;
  }

  Json search() => {
    'kind': 'tool',
    'name': branch['grant'] == 'memory' ? 'knowledge' : 'search',
    'args': {'query': '陈默'},
  };
  List<Json> hits(Json input) => [
    for (final e in input['history'])
      ...List<Json>.from(e['observation']?['matches'] ?? []),
  ];
  Json? testimony(Json j) => hits(j)
      .where(
        (h) =>
            h['quote'].contains(cases['testimony']) ||
            h['source'] == 'fact' &&
                jsonDecode(h['quote'])['value'] == '只听说过名字',
      )
      .lastOrNull;

  Future<Json> simple() async {
    if (branch['grant'] == 'memory') await act('rebuildMemory');
    final page = await start('g');
    if (scenario == 'private') {
      check(inputs.isEmpty && page['locations'].isEmpty, 'private grant');
      return {'result': 'gap', 'calls': 0, 'status': page['status']};
    }
    decide = (j) => search();
    await step();
    decide = (j) {
      final h = testimony(j);
      if (h == null) return {'kind': 'ask', 'text': '获准范围内缺少证词，能否补充来源？'};
      return {
        'kind': 'answer',
        'text': '只听说过姓名，不能证明亲见笔迹。',
        'refs': [h['ref']],
      };
    };
    await step();
    final hit = testimony(inputs.last);
    final log = goal()['sessions'].single['log'];
    final gap = hit == null;
    check(
      status()['jobs'].isEmpty &&
          inputs.length == 2 &&
          status()['phase'] == (gap ? 'waiting' : 'answered'),
      'short path',
    );
    if (!gap) {
      check(
        hit['chapter'] == 2 && log['text'].contains('不能证明亲见笔迹'),
        'wrong witness',
      );
      if (scenario == 'direct') check(hit['version'] == 'v2', 'wrong version');
    } else {
      check(
        goal()['sessions'].single['dialog'].last['text'].contains('缺少证词'),
        'silent gap',
      );
    }
    return {
      'result': gap ? 'gap' : 'hearsay',
      'calls': inputs.length,
      'source': ?hit?['source'],
      'chapter': ?hit?['chapter'],
      'matches': hits(inputs.last).length,
    };
  }

  Future<Json> team() async {
    final page = await start('g', all: true);
    check(page['locations'].first['chapter'] == 2, 'testimony missing');
    decide = (_) => search();
    await step();
    await step();
    for (var i = 1; i <= 2; i++) {
      decide = (_) => spawn('issue-$i', blind: true)..['args']['until'] = 101;
      await step();
    }
    for (final i in [2, 1]) {
      decide = (j) {
        check(
          j['history'].isEmpty &&
              !j.containsKey('catalog') &&
              !jsonEncode(j).contains(cases['testimony']) &&
              !(cases['report'] as List).any((v) => jsonEncode(j).contains(v)),
          'reader not independent',
        );
        return {
          'kind': 'report',
          'refs': [],
          'counterRefs': [],
          'gaps': [],
          'text': cases['report'][i - 1],
        };
      };
      await step(run: 'r$i');
    }
    for (final i in [2, 1]) {
      decide = (_) => waitFor('r$i');
      await step();
    }
    decide = (_) => {'kind': 'ask', 'text': '要保留姓名还是删去？'};
    final waiting = await step();
    check(
      waiting['phase'] == 'waiting' &&
          waiting['ranges'].isNotEmpty &&
          waiting['private'] == true &&
          waiting['attempts'] == 9,
      'not compressed $waiting',
    );
    if (scenario == 'revoke') {
      await control('g', 'revoke');
      restart();
      await refused(() async => recover(), 'draft_conflict');
      check(
        inputs.length == 9 && goal()['drafts'].isEmpty,
        'revoked history replayed',
      );
      return {
        'result': 'blocked',
        'calls': inputs.length,
        'ranges': waiting['ranges'],
      };
    }
    if (scenario == 'restart') {
      restart();
      final restored = recover();
      check(
        restored['phase'] == 'waiting' && inputs.length == 9,
        'unexpected wake',
      );
      for (final k in [
        'budget',
        'refs',
        'consumed',
        'jobs',
        'private',
        'ranges',
      ]) {
        check(digest(waiting[k]) == digest(status()[k]), 'restore changed $k');
      }
    }
    await step(reply: '保留姓名，说明只是听说。');
    check(inputs.length == 9, 'reply dispatched');
    decide = (j) {
      final List events = j['history'];
      check(
        events.last['author'] == '保留姓名，说明只是听说。' &&
            events.any((v) => v['navigationOnly'] != null),
        'lost author or fold',
      );
      final uses = <Json>[];
      for (final item in events) {
        final o = item['observation'];
        if (o?['report'] == null) continue;
        final i = (cases['report'] as List).indexOf(o['report']['text']);
        check(i >= 0 && o['run'] == 'r${i + 1}', 'misattributed report');
        uses.add({
          'run': o['run'],
          'adopt': i == 0,
          'reason': i == 0 ? '符合只听说的证词' : '作者要求保留姓名',
        });
      }
      check(uses.length == 2, 'missing reader');
      return {
        'kind': 'replace',
        'text': cases['replacement'],
        'refs': [testimony(j)!['ref']],
        'uses': uses,
      };
    };
    final finalState = await step();
    final d = goal()['drafts'].single;
    check(
      d['valid'] &&
          d['cited'].single['chapter'] == 2 &&
          d['cited'].single['version'] == 'v2',
      'invalid proof',
    );
    final reports = <String, dynamic>{
      for (final item in d['reports']) item['run']: item['use']['adopt'],
    };
    check(
      reports.length == 2 && reports['r1'] == true && reports['r2'] == false,
      'lost decisions',
    );
    final reg = await register('g');
    final command = accept(db.revision, reg['proposal']);
    await LibraryService(db).executeChange(command);
    await LibraryService(db).executeChange(command);
    final String actual = (await db.load()).work(book).chapters.last.body;
    check(
      actual ==
              (cases['original'] as String).replaceRange(
                3,
                10,
                cases['replacement'],
              ) &&
          db.revision == 2,
      'selection or duplicate commit',
    );
    await act('restoreVersion', {'chapterId': 'c101', 'versionId': 'v101'});
    check(
      (await db.load()).work(book).chapters.last.body == cases['original'] &&
          goal()['drafts'].single['valid'] == false,
      'undo revived proof',
    );
    return {
      'result': 'replace',
      'calls': inputs.length,
      'ranges': waiting['ranges'],
      'reports': reports,
      'consumed': finalState['consumed'],
      'budget': finalState['budget'],
      'citation': d['cited'].single,
      'body': digest(actual),
      'undo': true,
    };
  }

  LibraryCommand accept(int revision, String proposal) => command(
    'decision',
    revision,
    'acceptProposal',
    {'proposalId': proposal},
    target: CommandTarget.work(book),
  );

  Future<Json> timelineCase() async {
    await act('rebuildMemory');
    final page = db.impacts(book);
    final names = {for (final a in s8['events']) a[1]: a[0]};
    final ev = {for (final e in page['events']) names[e['text']]: e};
    final witness = ev['证词'], retelling = ev['转述'];
    check(
      (witness == null
              ? 'none'
              : witness['end'] <= retelling['start']
              ? 'before'
              : 'after') ==
          scenario,
      'witness offset',
    );
    for (final edge in s8['edges']) {
      if (edge[1].startsWith('plan:')) continue;
      await act('addCondition', {
        'target': ev[edge[1]]['anchor'],
        'source': ev[edge[0]][edge[2] == 'via' ? 'proof' : 'fact'],
        'type': 'cause',
        'mode': edge[2],
      });
    }
    for (final c in page['chapters']) {
      await act('verifyDependencies', {'node': c['node']});
    }
    Json summary() =>
        db.summaries(book)['nodes'].singleWhere((n) => n['chapter'] == 'c2');
    final old = summary()['source'];
    await db.derive({
      'kind': 'summary',
      'work': book,
      'source': old,
      'until': null,
    }, model);
    check(summary()['status'] == 'ready', 'summary missing');
    await start('g');
    await start('draft');
    decide = (_) => search();
    await step();
    await step(id: 'draft');
    decide = (_) => {'kind': 'ask', 'text': '还要核实什么？'};
    await step();
    decide = (j) => {
      'kind': 'replace',
      'text': '林舟提到陈默',
      'refs': [hits(j).single['ref']],
    };
    await step(id: 'draft');
    final reg = await register('draft');
    final unchanged = (await db.load()).work(book).currentHeads;
    final count = inputs.length;
    model.calls.clear();
    await act('saveChapter', {
      'chapterId': 'c2',
      'body': s8['edits']['sealed'],
    });
    check(db.covered(book) == 1 && model.calls.isEmpty, 'stale memory');
    check(
      summary()['status'] == 'stale' && summary()['source'] != old,
      'old summary reused',
    );
    restart();
    await refused(() async => recover(), 'draft_conflict');
    await refused(
      () => LibraryService(
        db,
      ).executeChange(accept(db.revision, reg['proposal'])),
      'draft_conflict',
    );
    await act('rebuildMemory');
    final changed = db.impacts(book);
    final reviews = [for (final r in changed['reviews']) r['number']];
    check(
      digest(reviews) == digest(s8['expected'][scenario]),
      'reviews $scenario $reviews',
    );
    check(
      model.calls.length == 1 && model.calls.single.number == 2,
      'unexpected extraction',
    );
    final state = [
      for (final v in db.stateAt(book, 7).values) names[v['evidence']['text']],
    ];
    check(
      (s8['expected']['unaffected'] as List).every(state.contains) &&
          !state.contains('读信'),
      'facts',
    );
    final known = db.locateHistory(
      request('fresh', observer: '林舟'),
      HistoryQuery('指认', subject: '指认', property: '姓名'),
      scope: historical(kind: HistoryKind.memory),
    );
    final fresh = known.locations;
    for (final (i, _) in fresh.indexed) {
      final Json f = jsonDecode(known.select([i]).read().single['quote']);
      check(
        f['subject'] == '指认' &&
            f['observer'] == '林舟' &&
            f['property'] == '姓名' &&
            f['value'] == '陈默',
        'ambiguous memory',
      );
    }
    check(
      scenario == 'before' ? fresh.single['chapter'] == 3 : fresh.isEmpty,
      'wrong observer knowledge',
    );
    await act('restoreVersion', {'chapterId': 'c2', 'versionId': 'v2'});
    restart();
    check(
      digest((await db.load()).work(book).currentHeads) == digest(unchanged) &&
          db.covered(book) == 101 &&
          db.impacts(book)['reviews'].isNotEmpty,
      'restore mismatch',
    );
    await refused(() async => recover(), 'draft_conflict');
    await refused(
      () => LibraryService(
        db,
      ).executeChange(accept(db.revision, reg['proposal'])),
      'draft_conflict',
    );
    await refused(
      () => act('proposeChapter', {'instruction': '继续'}),
      'review_required',
    );
    await act('rejectProposal', {'proposalId': reg['proposal']});
    check(
      inputs.length == count && !goal('draft')['drafts'].single['valid'],
      'stale reuse',
    );
    return {
      'result': 'blocked',
      'calls': count,
      'reviews': reviews,
      'witness': ?witness?['start'],
      'retelling': retelling['start'],
      'knowledge': [for (final f in fresh) f['chapter']],
      'reextracted': [for (final call in model.calls) call.number],
      'summaryStale': true,
      'restored': true,
      'reviewRequired': true,
    };
  }

  Future<Json> run() async {
    open();
    try {
      seed();
      final row = timeline
          ? await timelineCase()
          : ['team', 'restart', 'revoke'].contains(scenario)
          ? await team()
          : await simple();
      check(row['result'] == branch['expected'], 'unexpected $scenario');
      return {'id': scenario, ...row};
    } finally {
      db.close();
    }
  }
}

Future<void> main() async {
  final cases = fileJson('$archive/cases.json'),
      sample = fileJson('tool/s8/case.json');
  final cwd = Directory.current;
  final temp = (Directory(
    '.local',
  )..createSync()).createTempSync('h75-ferry-').absolute;
  try {
    Directory.current = temp;
    for (final c in cases['branches']) {
      stdout.writeln(jsonEncode(await Ferry(cases, sample, c).run()));
    }
  } finally {
    Directory.current = cwd;
    temp.deleteSync(recursive: true);
  }
}
