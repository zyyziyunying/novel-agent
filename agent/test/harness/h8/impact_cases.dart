// Offline controls for chronology and for a dependent chapter after the edit.
import 'package:novel_agent/novel_agent.dart';
import 'package:novel_agent/src/harness/protocol.dart' show digest;
import 'package:novel_contracts/novel_contracts.dart';

import '../../../tool/h7_baseline.dart' show seedBook;
import '../../../tool/h7_retrieval_fixture.dart' show book, setBody;
import '../../story_test.dart' show event;
import '../h7/ferry.dart' as h7;
import 'studio.dart';

/// Run the frozen timeline on a fresh site. The separate 101-chapter control
/// measures actual story events, not counts copied from a previous receipt.
Future<Json> chronology(String scenario, Json ferryPlan, Json s8) async {
  if (!const {'none', 'before', 'after'}.contains(scenario)) {
    throw ArgumentError.value(scenario);
  }
  final Json branch = ferryPlan['branches'].singleWhere(
    (b) => b['id'] == scenario,
  );
  return h7.Ferry(ferryPlan, s8, branch).run();
}

const _next = '阿岚见林舟欲言，放下船桨。';

List<Occurrence> _events(ChapterInput chapter) {
  final body = chapter.body;
  final occurrence = switch (chapter.number) {
    2 => ('信封', '开合', '封着'),
    101 when body.contains('正要开口') => ('林舟', '动作', '正要开口'),
    101 => ('林舟', '陈述', '那时信还封着'),
    102 => ('阿岚', '动作', '放下船桨'),
    _ => null,
  };
  if (occurrence == null) return [];
  final (subject, property, quote) = occurrence;
  return [
    event(
      quote,
      start: body.indexOf(quote),
      subject: subject,
      property: property,
    ),
  ];
}

/// Chapter 102 explicitly requires the old *passage* in chapter 101. A
/// conflict must therefore survive an unchanged chapter 102 and a successful
/// rebuild. Undo repairs the evidence, leaving the author's review pending.
Future<Json> downstream(Studio s) async {
  seedBook(s.sql, 102);
  final String original = s.plan['original'];
  final List selection = s.plan['selection'];
  setBody(s.sql, 2, s.plan['sealed']);
  setBody(s.sql, 101, original);
  setBody(s.sql, 102, _next);
  s.model.run = _events;
  await s.act('rebuildMemory');

  Json find(Json page, String text) =>
      page['events'].singleWhere((e) => e['text'] == text);
  final page = s.db.impacts(book);
  final source = find(page, '正要开口')['proof'];
  final target = find(page, '放下船桨')['anchor'];
  await s.act('addCondition', {
    'target': target,
    'source': source,
    'type': 'cause',
    'mode': 'via',
  });
  for (final chapter in page['chapters']) {
    if (chapter['number'] >= 101) {
      await s.act('verifyDependencies', {'node': chapter['node']});
    }
  }

  final condition = <String>[];
  void verifyLink(Json page, String status) {
    final next = find(page, '放下船桨');
    final Json edge = next['checks'].single;
    condition.add(edge['status']);
    h7.check(
      next['anchor'] == target &&
          edge['source'] == source &&
          edge['mode'] == 'via' &&
          edge['status'] == status,
      'wrong downstream proof',
    );
  }

  verifyLink(s.db.impacts(book), 'met');
  final coverage = [s.db.covered(book)];
  final before = (await s.db.load()).work(book);
  final baseline = digest(s.db.stateAt(book, 102));
  h7.check(
    coverage.single == 102 &&
        s.db.itemReviews(book).isEmpty &&
        !before.chapters.last.needsReview,
    'unverified initial state',
  );
  s.model.calls.clear();

  await s.start('new', query: '封着', text: '按原文只写当时的信封。');
  await s.search('new', '封着');
  await s.replace('new', s.plan['C']);
  final registration = await s.register('new');
  await s.decide(registration['proposal'], accept: true);
  final accepted = (await s.db.load()).work(book);
  final edited = accepted.chapters[100].body;
  final expected = original.replaceRange(
    selection.first,
    selection.last,
    s.plan['C'],
  );
  coverage.add(s.db.covered(book));
  h7.check(
    edited == expected &&
        accepted.currentHeads['c101'] != 'v101' &&
        digest({...accepted.currentHeads, 'c101': 'v101'}) ==
            digest(before.currentHeads) &&
        coverage.last == 100 &&
        s.model.calls.isEmpty &&
        accepted.chapters.last.needsReview &&
        accepted.chapters.last.body == _next &&
        s.db.impacts(book)['changes'].first['targets'].single == target,
    'acceptance failed to invalidate downstream memory',
  );
  await s.act('rebuildMemory');
  coverage.add(s.db.covered(book));
  final calls = [for (final c in s.model.calls) c.number];
  final rebuilt = s.db.impacts(book);
  verifyLink(rebuilt, 'missing');
  final Json issue = rebuilt['reviews'].single;
  final reviews = s.db.itemReviews(book);
  h7.check(
    coverage.last == 102 &&
        calls.single == 101 &&
        digest(reviews) == digest(s.plan['reviews']['downstream']) &&
        issue['target'] == target &&
        issue['number'] == 102 &&
        issue['checks'].single['source'] == source &&
        digest(s.db.stateAt(book, 102)) != baseline,
    'lost dependence after rebuild',
  );

  await s.act('restoreVersion', {'chapterId': 'c101', 'versionId': 'v101'});
  s.restart();
  final restored = (await s.db.load()).work(book);
  final finalPage = s.db.impacts(book);
  coverage.add(s.db.covered(book));
  verifyLink(finalPage, 'met');
  final afterUndo = s.db.itemReviews(book);
  final draft = s.db.authorView(book)['goals'].single['drafts'].single;
  h7.check(
    coverage.last == 102 &&
        digest(restored.currentHeads) == digest(before.currentHeads) &&
        digest(s.db.stateAt(book, 102)) == baseline &&
        restored.chapters[100].body == original &&
        restored.chapters.last.body == _next &&
        restored.chapters.last.needsReview &&
        draft['valid'] == false &&
        draft['status'] == 'accepted' &&
        digest(afterUndo) == digest(reviews) &&
        finalPage['reviews'].single['id'] == issue['id'] &&
        s.model.calls.length == 1,
    'undo failed to restore memory or cleared outstanding review',
  );
  await h7.refused(
    () => s.act('proposeChapter', {'instruction': '继续'}),
    'review_required',
  );
  return {
    'coverage': coverage,
    'reviews': reviews,
    'afterUndo': afterUndo,
    'reextracted': calls,
    'condition': condition,
    'status': 'review_required',
    'next': digest(restored.chapters.last.body),
    'accepted': digest(edited),
    'final': digest(restored.chapters[100].body),
  };
}
