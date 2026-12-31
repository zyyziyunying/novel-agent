// H8.3 author qualification study. Run at the repository root, offline only.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_agent/src/harness/protocol.dart' show digest;
import 'package:novel_contracts/novel_contracts.dart';

import '../../../tool/h7_baseline.dart' show seedBook;
import '../../../tool/h7_retrieval_fixture.dart'
    show book, dispute, historical, setBody;
import '../../../tool/h8_evidence.dart' show isolated, require;
import '../../story_test.dart' show event;
import '../../support/library_commands.dart' show command;
import '../h7/ferry.dart' as h7;
import 'impact_cases.dart';
import 'ordering_cases.dart';
import 'studio.dart';

part 'renewal_cases.dart';

const archive = 'docs/research/runs/2026-12-31-h83';
Future<String> refused(
  FutureOr<Object?> Function() action, [
  String reason = 'draft_conflict',
]) async {
  try {
    await action();
  } on LibraryFailure catch (e) {
    require(e.code == reason, 'expected $reason, got ${e.code}');
    return e.code;
  }
  throw StateError('missing refusal $reason');
}

void seed(Studio s, String id, String name) {
  seedBook(s.sql, 101);
  setBody(s.sql, 101, s.plan['original']);
  setBody(s.sql, 2, s.plan['first']);
  setBody(s.sql, 3, s.plan['late']);
  setBody(s.sql, 11, name == 'privateNoise' ? '船夫的私信暗号是陈默。' : '船夫的私信暗号是水鸟。');
  if (id == 'A04') {
    for (var n = 2; n <= 6; n++) {
      final String text = n == 2 ? s.plan['first'] : '陈默是第$n幅画的同名人物。';
      setBody(s.sql, n, ('${'潮' * 256}$text').padRight(900, '雨'));
    }
  }
  s.model.run = (c) {
    final body = c.body;
    if (c.number == 2 && body.contains(s.plan['first'])) {
      return [
        event(
          s.plan['first'],
          subject: '陈默',
          property: '姓名',
          observer: '林舟',
          value: '只听说过名字',
        ),
      ];
    }
    if (c.number == 2 && body.contains('封着')) {
      return [
        event(
          '封着',
          start: body.indexOf('封着'),
          subject: '信封',
          property: '开合',
          observer: '林舟',
        ),
      ];
    }
    if (c.number == 11) {
      return [event(body, subject: '陈默', property: '暗号', observer: '船夫')];
    }
    return [];
  };
}

Future<void> first(Studio s) async {
  await s.start('g');
  await s.search('g', '陈默');
  await s.replace('g', s.plan['A']);
  require(
    s.draft('g')['valid'] && s.draft('g')['cited'].single['version'] == 'v2',
    'invalid A',
  );
}

Future<void> add(Studio s) async {
  await s.control(
    'g',
    'add',
    id: 'b',
    fields: {'session': 'g', 'text': s.plan['correction']},
  );
  await s.search('b', '陈默');
  await s.replace('b', s.plan['B']);
  require(
    s.draft('g')['valid'] &&
        s.draft('b')['valid'] &&
        s.draft('g')['id'] != s.draft('b')['id'] &&
        s.views.last['goal'].contains(s.plan['correction']) &&
        s.context('b')['parent'] == 'g',
    'separate drafts',
  );
}

Future<Json> versions(Studio s, String name) async {
  final before = s.db.revision;
  await first(s);
  if (name == 'first') {
    require(
      s.db.revision == before && s.db.covered(book) == 0,
      'draft changed book',
    );
    return {
      'body': digest(s.db.body(book, 'c101', 'v101')),
      'revision': before,
    };
  }
  await add(s);
  require(
    s.db.revision == before && s.goal('g')['drafts'].length == 2,
    'candidates wrote proposals',
  );
  if (name == 'add') {
    return {
      'valid': ['g', 'b'],
    };
  }
  if (name == 'cancel' || name == 'retry') {
    await s.control('g', name, id: 'branch', fields: {'session': 'b'});
    require(
      s.draft('g')['valid'] && !s.draft('b')['valid'],
      'wrong cancellation scope',
    );
    if (name == 'retry') {
      require(
        digest(s.context('branch')['grants']) ==
                digest(s.context('b')['grants']) &&
            s.context('branch')['instruction'] == s.context('b')['instruction'],
        'retry escalated',
      );
      await s.search('branch', '陈默');
      await s.replace('branch', s.plan['B']);
    }
    final failure = await refused(() => s.register('b'));
    await s.register('g');
    return {'blocked': failure, 'branch': name};
  }
  final pending = name != 'correctDraft';
  final q = s.registration('b');
  final reg = pending ? await s.send(q) : null;
  final revision = s.db.revision;
  if (name == 'reselect') {
    await s.control('g', 'reselect');
    require(
      s.goal('g')['round'] == 2 &&
          s.draft('g')['valid'] &&
          !s.draft('b')['valid'],
      'round',
    );
    await s.register('g');
  } else {
    await s.control(
      'g',
      'correct',
      id: 'fix',
      fields: {'text': s.plan['correction'], 'grants': <String>[]},
    );
    require(
      s.goal('g')['target'] == 2 &&
          s.context('fix')['history'] == null &&
          !s.draft('g')['valid'] &&
          !s.draft('b')['valid'] &&
          s.db.revision == revision,
      'correction did not retire both drafts',
    );
    await s.step(
      'fix',
      actor: (view) async {
        require(
          view['history'].isEmpty &&
              !view['canEdit'] &&
              view['tools'].isEmpty &&
              view['goal'] == s.plan['correction'],
          'scope inherited',
        );
        return {'kind': 'ask', 'text': '请指定可查证的范围。'};
      },
    );
  }
  s.restart();
  final rejected = <String>[];
  if (name != 'reselect') rejected.add(await refused(() => s.register('g')));
  if (reg == null) {
    rejected.add(await refused(() => s.register('b')));
  } else {
    require(
      digest(await s.send(q)) == digest(reg),
      'replay changed registration',
    );
    rejected.add(await refused(() => s.decide(reg['proposal'], accept: true)));
    await s.decide(reg['proposal'], accept: false);
  }
  return {
    'round': s.goal('g')['round'],
    'target': s.goal('g')['target'],
    'blocked': rejected,
  };
}

Future<Json> fold(Studio s, String name) async {
  await s.start('g', last: 6);
  for (var i = 0; i < 5; i++) {
    await s.step(
      'g',
      actor: (view) async {
        final List catalog = view['catalog'];
        require(
          catalog.length == 5 && catalog[i]['chapter'] == i + 2,
          'wrong grant',
        );
        return {'kind': 'tool', 'name': 'read', 'args': catalog[i]};
      },
    );
  }
  final revision = s.db.revision;
  void checkFold(Json j) {
    final history = j['history'] as List;
    final nav = history.singleWhere(
      (e) => e['navigationOnly'] != null,
    )['navigationOnly'];
    require(
      nav['first'] == 2 &&
          nav['last'] == 2 &&
          visible(j).length == 4 &&
          !jsonEncode(j).contains('第3幅画') &&
          !visible(j).any((h) => h['chapter'] == 3),
      'dependent quote still visible',
    );
  }

  if (name == 'foldDeliver') {
    final blocked = await refused(
      () => s.step(
        'g',
        actor: (view) async {
          checkFold(view);
          final result = s.proposal(view, s.plan['A']);
          dispute(s.sql, 3);
          return result;
        },
      ),
    );
    require(
      s.goal('g')['drafts'].isEmpty &&
          s.db.revision == revision &&
          s.blocked == 'staleProjection',
      'late draft escaped',
    );
    return {'blocked': blocked, 'phase': 'delivery', 'changed': 3};
  }
  await s.step(
    'g',
    actor: (view) async {
      checkFold(view);
      return s.proposal(view, s.plan['A']);
    },
  );
  final draft = s.draft('g');
  require(
    draft['valid'] &&
        draft['sources'].length == 5 &&
        draft['cited'].single['chapter'] == 2 &&
        draft['sources'][1]['chapter'] == 3,
    'lost hidden dependency',
  );
  final reg = name == 'foldRegister' ? null : await s.register('g');
  final current = s.db.revision;
  if (name == 'foldRestore') {
    await s.act('saveChapter', {'chapterId': 'c3', 'body': '画上无人。'});
    require(!s.draft('g')['valid'], 'changed source still valid');
    await s.act('restoreVersion', {'chapterId': 'c3', 'versionId': 'v3'});
    require(
      (await s.db.load()).work(book).currentHeads['c3'] == 'v3',
      'head not restored',
    );
  } else {
    // Hold revision, heads, history pins and goal constant. The unrelated
    // dispute is a control for invalidating only an actually selected grant.
    dispute(s.sql, 9);
    require(s.draft('g')['valid'], 'unrelated dispute disqualified draft');
    dispute(s.sql, 3);
    require(s.db.revision == current, 'unexpected revision');
  }
  s.restart();
  require(!s.draft('g')['valid'], 'revived draft');
  final failure = reg == null
      ? await refused(() => s.register('g'))
      : await refused(() => s.decide(reg['proposal'], accept: true));
  return {
    'blocked': failure,
    'phase': reg == null ? 'register' : 'accept',
    'changed': 3,
    'sameRevision': s.db.revision == current,
  };
}

Future<Json> executeCase(
  Json plan,
  Json ferry,
  Json s8,
  String id,
  String name,
) async {
  if (['none', 'before', 'after'].contains(name)) {
    return {'outcome': await chronology(name, ferry, s8)};
  }
  final s = Studio(plan, limit: id == 'A04' ? 8192 : 16384);
  try {
    if (name != 'downstream') seed(s, id, name);
    final Json outcome = await switch (id) {
      'A01' || 'A02' || 'A03' => versions(s, name),
      'A04' => fold(s, name),
      'A06' => privacy(s, name),
      'A07' => withdraw(s, name),
      'A09' || 'A10' => orderingCase(s, name),
      'A12' when name == 'downstream' => downstream(s),
      'A05' || 'A08' || 'A11' || 'A12' => renew(s, name),
      _ => throw StateError('unknown group'),
    };
    return {'outcome': outcome, ...s.audit()};
  } finally {
    s.db.close();
  }
}

Future<void> main(List<String> args) async {
  if (args.isNotEmpty) throw const FormatException('只允许固定合成题面');
  final plan = h7.fileJson('$archive/cases.json');
  final ferry = h7.fileJson('${h7.archive}/cases.json'),
      s8 = h7.fileJson('tool/s8/case.json');
  await isolated(() async {
    for (var i = 0; i < plan['samples']; i++) {
      for (final e in (plan['cases'] as Json).entries) {
        for (final String name in e.value) {
          final row = await executeCase(plan, ferry, s8, e.key, name);
          stdout.writeln(
            jsonEncode({'id': e.key, 'case': name, 'sample': i, ...row}),
          );
        }
      }
    }
  });
}
