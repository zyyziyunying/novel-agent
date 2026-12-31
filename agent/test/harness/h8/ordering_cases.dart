// A09–A10. All control changes and proposal decisions use the author's
// real transaction boundary. No clock sleeps or direct manuscript writes.
import 'dart:async';
import 'dart:convert';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_agent/src/harness/protocol.dart' show digest;
import 'package:novel_contracts/novel_contracts.dart';

import '../../../tool/h7_retrieval_fixture.dart' show book;
import '../../../tool/h8_evidence.dart' show require;
import '../h2/scenario.dart' show spawn, waitFor;
import 'studio.dart';

Future<String> _denied(String expected, Future<Json> Function() call) async {
  try {
    await call();
  } on LibraryFailure catch (e) {
    require(e.code == expected, '${e.code} instead of $expected');
    return e.code;
  }
  throw StateError('operation succeeded despite $expected');
}

const _opinions = {'r1': '保留姓名，只写听说。', 'r2': '删去姓名，保留犹豫。'};

Json _reader(Studio s, String run, Json view) {
  final encoded = jsonEncode(view);
  require(
    view['history'].isEmpty &&
        view['tools'].isEmpty &&
        view['canEdit'] == false &&
        !view.containsKey('catalog') &&
        !view.containsKey('collaboration') &&
        !encoded.contains(s.plan['first']) &&
        !_opinions.values.any(encoded.contains),
    'reader saw parent evidence or an earlier report',
  );
  return {
    'kind': 'report',
    'text': _opinions[run]!,
    'refs': [],
    'counterRefs': [],
    'gaps': [],
  };
}

Future<Json> _reports(Studio s, {required bool late}) async {
  await s.start(
    'g',
    grants: ['read', 'edit', 'delegate'],
    text: '核实并保留姓名，只据授权材料拟稿。',
  );
  await s.search('g', '陈默');
  for (var i = 1; i <= 2; i++) {
    final command = spawn('k$i', blind: true)..['args']['until'] = 101;
    await s.step('g', schedule: command);
  }
  for (final run in late ? ['r1'] : ['r2', 'r1']) {
    await s.step('g', run: run, actor: (view) async => _reader(s, run, view));
    await s.step('g', schedule: waitFor(run));
  }
  if (late) return _lateReply(s);
  final status = await s.step(
    'g',
    actor: (view) async {
      final uses = <Json>[];
      for (final entry in view['history']) {
        final o = entry['observation'];
        if (o?['report'] == null) continue;
        final String run = o['run'];
        require(o['report']['text'] == _opinions[run], 'wrong speaker');
        uses.add({
          'run': run,
          'adopt': run == 'r1',
          'reason': run == 'r1' ? '符合听说的证词' : '作者要求保留姓名',
        });
      }
      require(uses.length == 2, 'missing report');
      return s.proposal(view, s.plan['B'], uses: uses);
    },
  );
  final Json draft = s.draft('g');
  final List reports = draft['reports'];
  final order = [for (final r in reports) r['run']];
  final choices = [for (final r in reports) r['use']['adopt']];
  require(
    draft['valid'] &&
        draft['cited'].length == 1 &&
        digest(order) == digest(['r2', 'r1']) &&
        digest(order) == digest(status['consumed']) &&
        digest(choices) == digest([false, true]) &&
        reports.every(
          (r) =>
              r['sources'].isEmpty &&
              r['run'] == r['use']['run'] &&
              r['text'] == _opinions[r['run']],
        ),
    'lost report provenance',
  );
  return {'consumed': order, 'uses': choices, 'independent': reports.length};
}

Future<Json> _lateReply(Studio s) async {
  // r1 has already been consumed. Let r2 start, commit the correction,
  // then return its answer. Neither report may enter the corrected branch.
  final entered = Completer<void>();
  final release = Completer<void>();
  final pending = _denied(
    'draft_conflict',
    () => s.step(
      'g',
      run: 'r2',
      actor: (view) async {
        entered.complete();
        await release.future;
        return _reader(s, 'r2', view);
      },
    ),
  );
  await Future.any([
    entered.future,
    pending.then<void>((_) => throw StateError('reader did not enter')),
  ]);
  final fix = s.request('g', 'correct', {
    'text': s.plan['correction'],
    'grants': <String>[],
  }, id: 'fix');
  try {
    await s.send(fix);
  } finally {
    release.complete();
  }
  final reason = await pending;
  final blocked = s.blocked;
  final old = s.status('g');
  require(
    blocked == 'staleProjection' &&
        old['attempts'] == 6 &&
        old['budget']['unknown'] == 0 &&
        old['budget']['held'] == 0 &&
        digest(old['consumed']) == digest(['r1']) &&
        s.goal('g')['drafts'].isEmpty,
    'late report consumed or reservation leaked',
  );
  await s.send(fix);
  final fresh = await s.step(
    'fix',
    actor: (view) async {
      final encoded = jsonEncode(view);
      require(
        view['history'].isEmpty &&
            view['target'] == 2 &&
            !encoded.contains(s.plan['first']) &&
            !_opinions.values.any(encoded.contains) &&
            !view['canEdit'] &&
            view['tools'].isEmpty,
        'inherited evidence',
      );
      return {'kind': 'ask', 'text': '请提供当前授权下的证据。'};
    },
  );
  require(
    fresh['phase'] == 'waiting' &&
        fresh['consumed'].isEmpty &&
        fresh['refs'].isEmpty &&
        s.goal('g')['drafts'].isEmpty,
    'new unauthorized draft',
  );
  return {
    'late': reason,
    'window': blocked,
    'consumed': old['consumed'],
    'unknown': old['budget']['unknown'],
    'target': s.goal('g')['target'],
    'newRefs': fresh['refs'],
    'phase': fresh['phase'],
  };
}

Future<Json> _registrationRace(Studio s) async {
  await s.control(
    'g',
    'add',
    fields: {'session': 'g', 'text': s.plan['correction']},
    id: 'b',
  );
  await s.search('b', '陈默');
  await s.replace('b', s.plan['B']);
  final first = s.registration('g'), second = s.registration('b');
  require(
    first.data['revision'] == second.data['revision'] &&
        first.data['round'] == second.data['round'],
    'unequal starting revision',
  );
  // Submit both before awaiting either. First lock holder registers. Refresh
  // the losing request to distinguish stale revision from round exclusivity.
  final won = s.send(first);
  final failed = _denied('version_conflict', () => s.send(second));
  final reg = await won;
  final stale = await failed;
  final refreshed = await _denied('draft_conflict', () => s.register('b'));
  s.restart();
  final replay = await s.send(first);
  final proposals = (await s.db.load()).work(book).proposals;
  require(
    s.db.revision == 1 &&
        proposals.length == 1 &&
        proposals.single.proposal.id == reg['proposal'] &&
        digest(replay) == digest(reg) &&
        s.draft('g')['proposal'] == reg['proposal'] &&
        s.draft('b')['proposal'] == null &&
        s.draft('b')['valid'] &&
        s.db.receipt(second.id) == null,
    'round got a second proposal',
  );
  return {
    'winner': 'g',
    'loser': 'b',
    'first': stale,
    'refreshed': refreshed,
    'registrations': proposals.length,
    'revision': s.db.revision,
  };
}

Future<Json> _decisionRace(Studio s, String name) async {
  final register = s.registration('g');
  final reg = await s.send(register);
  final String pid = reg['proposal'];
  final accept = s.decision(pid, accept: true);
  final correct = name == 'correctionFirst';
  final operation = correct ? 'correct' : 'revoke';
  final control = s.request('g', operation, {
    if (correct) 'text': s.plan['correction'],
    if (correct) 'grants': <String>[],
  }, id: correct ? 'fix' : null);
  final accepted = name == 'acceptFirst';
  late final String denied;
  if (accepted) {
    await s.submit(accept);
    await s.send(control);
    require(s.db.revision == 2, 'control changed accepted revision');
  } else {
    // Submission has begun, but LibraryService awaits initialization. The
    // author control commits before the decision reaches its write lock.
    final queued = _denied('draft_conflict', () => s.submit(accept));
    await s.send(control);
    denied = await queued;
    require(
      s.db.revision == accept.expectedRevision &&
          s.db.receipt(accept.requestId) == null &&
          s.draft('g')['status'] == 'pending',
      'control bypassed or revision changed',
    );
  }
  s.restart();
  await s.send(register);
  await s.send(control);
  require(!s.draft('g')['valid'], 'old eligibility revived');
  final Json result;
  if (accepted) {
    final replay = await s.submit(accept);
    require(replay['reused'] == true, 'accepted twice');
    result = {
      'denied': await _denied(
        'draft_conflict',
        () => s.decide(pid, accept: true),
      ),
      'wrongReplay': await _denied(
        'request_conflict',
        () => s.submit(s.decision(pid, accept: false, id: accept.requestId)),
      ),
    };
  } else {
    result = {
      'denied': denied,
      'afterRestart': await _denied('draft_conflict', () => s.submit(accept)),
    };
    await s.decide(pid, accept: false);
  }
  final status = s.draft('g')['status'];
  final work = (await s.db.load()).work(book);
  final text = work.chapters.last.body;
  final String original = s.plan['original'];
  final List sel = s.plan['selection'];
  require(
    s.db.revision == 2 &&
        status == (accepted ? 'accepted' : 'rejected') &&
        text ==
            (accepted
                ? original.replaceRange(sel[0], sel[1], s.plan['A'])
                : original) &&
        s.views.length == 2 &&
        work.proposals.length == 1,
    'decision effect mismatch',
  );
  return {
    'control': operation,
    ...result,
    'status': status,
    'final': digest(text),
    'revision': s.db.revision,
  };
}

Future<Json> orderingCase(Studio s, String name) async {
  if (name == 'opposite' || name == 'lateReply') {
    return _reports(s, late: name == 'lateReply');
  }
  if (!const {
    'oneRound',
    'correctionFirst',
    'acceptFirst',
    'revokeFirst',
  }.contains(name)) {
    throw ArgumentError.value(name);
  }
  await s.start('g');
  await s.search('g', '陈默');
  await s.replace('g', s.plan['A']);
  return name == 'oneRound' ? _registrationRace(s) : _decisionRace(s, name);
}
