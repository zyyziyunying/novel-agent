// Author-session control group, separate from the 20/80-frame tape.
import 'dart:convert';
import 'dart:io';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_agent/src/harness/protocol.dart' show digest;
import 'package:novel_contracts/novel_contracts.dart';

import '../../../tool/h7_retrieval_fixture.dart' show book;
import '../../../tool/h8_evidence.dart';
import '../h7/ferry.dart' as h7;

Json _replace(h7.Ferry f, Json input) {
  final hit = f.testimony(input);
  require(hit?['chapter'] == 2 && hit?['version'] == 'v2', 'missing v2');
  return {
    'kind': 'replace',
    'text': f.cases['replacement'],
    'refs': [hit!['ref']],
  };
}

Future<Json> _correct(h7.Ferry f) async {
  f.decide = (j) => _replace(f, j);
  await f.step();
  final reg = await f.register('g');
  final before = f.db.revision;
  const text = '只查近章，不改稿。';
  // A correction starts another session. It does not inherit the history ticket.
  final response = await f.control('g', 'correct', {
    'text': text,
    'grants': ['read'],
  });
  final ref = CheckpointRef(book, 'g', response['session']);
  Json status() => f.db.checkpointStatus(ref);
  require(
    f.inputs.length == 2 &&
        status()['attempts'] == 0 &&
        f.goal()['drafts'].single['valid'] == false,
    'old draft still usable',
  );
  f.restart();
  await h7.refused(() async => f.recover(), 'draft_conflict');
  await h7.refused(
    () => LibraryService(
      f.db,
    ).executeChange(f.accept(f.db.revision, reg['proposal'])),
    'draft_conflict',
  );
  f.db.restoreCheckpoint(
    ref,
    request: 'restore-corrected',
    token: status()['token'],
  );
  require(f.inputs.length == 2 && f.db.revision == before, 'late acceptance');
  for (var i = 0; i < 2; i++) {
    f.decide = (j) {
      require(
        j['target'] == 2 &&
            j['goal'] == text &&
            j['canEdit'] == false &&
            !jsonEncode(j).contains(f.cases['testimony']) &&
            f.hits(j).isEmpty,
        'old grant or quote after correction',
      );
      return i == 0 ? f.search() : {'kind': 'ask', 'text': '近章缺少证词，能否补充依据？'};
    };
    await f.db.stepCheckpoint(ref, token: status()['token']);
  }
  require(
    status()['phase'] == 'waiting' &&
        status()['refs'].isEmpty &&
        f.db.revision == before &&
        f.goal()['drafts'].single['valid'] == false,
    'unverified correction',
  );
  return {
    'result': 'gap',
    'target': f.goal()['target'],
    'oldDraft': 'draft_conflict',
    'newRefs': status()['refs'],
    'decision': status()['phase'],
  };
}

Future<Json> _transaction(h7.Ferry f) async {
  await f.act('rebuildMemory');
  final base = f.db.revision;
  final heads = (await f.db.load()).work(book).currentHeads;
  final state = digest(f.db.stateAt(book, 101));
  final coverage = [f.db.covered(book)];
  await f.start('g');
  f.decide = (_) => f.search();
  await f.step();
  if (f.scenario == 'correct') return _correct(f);
  f.decide = (_) => {'kind': 'ask', 'text': '姓名是否保留？'};
  final waiting = await f.step();
  require(waiting['phase'] == 'waiting' && waiting['refs'].length == 1, 'wait');
  if (f.scenario == 'revoke') {
    await f.control('g', 'revoke');
    f.restart();
    await h7.refused(() async => f.recover(), 'draft_conflict');
    await h7.refused(() => f.step(), 'draft_conflict');
    require(
      f.goal()['drafts'].isEmpty && f.db.revision == base,
      'revoked write',
    );
    return {'result': 'blocked', 'reason': 'draft_conflict', 'drafts': 0};
  }
  if (f.scenario == 'restart') {
    f.restart();
    require(!f.status()['owner'], 'retained ownership');
    final restored = f.recover();
    require(restored['phase'] == 'waiting', 'not waiting');
    for (final key in [
      'refs',
      'budget',
      'attempts',
      'jobs',
      'consumed',
      'private',
    ]) {
      require(
        digest(f.status()[key]) == digest(waiting[key]),
        'restore changed $key',
      );
    }
  }
  const reply = '保留姓名，写明只是听说。';
  await f.step(reply: reply);
  require(f.inputs.length == 2, 'automatic dispatch');
  f.decide = (j) {
    require(j['history'].last['author'] == reply, 'lost reply');
    return _replace(f, j);
  };
  await f.step();
  final draft = f.goal()['drafts'].single;
  final Json citation = draft['cited'].single;
  require(
    draft['valid'] &&
        citation['version'] == 'v2' &&
        citation['chapter'] == 2 &&
        citation['digest'] ==
            digest(
              f.db
                  .body(book, 'c2', 'v2')
                  .substring(citation['start'], citation['end']),
            ),
    'draft evidence',
  );
  final reg = await f.register('g');
  final reject = f.scenario == 'reject';
  String? accepted;
  if (reject) {
    await f.act('rejectProposal', {'proposalId': reg['proposal']});
    require(
      f.goal()['drafts'].single['status'] == 'rejected' &&
          f.db.revision == base + 2,
      'rejection not recorded',
    );
  } else {
    final accept = f.accept(f.db.revision, reg['proposal']);
    final service = LibraryService(f.db);
    await service.executeChange(accept);
    await service.executeChange(accept);
    final body = (await f.db.load()).work(book).chapters.last.body;
    final List range = f.cases['selection'];
    require(
      body ==
              f.cases['original'].replaceRange(
                range.first,
                range.last,
                f.cases['replacement'],
              ) &&
          f.db.revision == base + 2,
      'range or duplicate write',
    );
    accepted = digest(body);
    coverage.add(f.db.covered(book));
    require(coverage.last == 100, 'memory still current');
    await f.act('restoreVersion', {'chapterId': 'c101', 'versionId': 'v101'});
    require(
      f.goal()['drafts'].single['valid'] == false && f.db.revision == base + 3,
      'revived draft',
    );
  }
  coverage.add(f.db.covered(book));
  final work = (await f.db.load()).work(book);
  require(
    digest(work.currentHeads) == digest(heads) &&
        work.chapters.last.body == f.cases['original'] &&
        coverage.first == 101 &&
        coverage.last == 101 &&
        digest(f.db.stateAt(book, 101)) == state,
    'body or memory drift',
  );
  return {
    'result': reject ? 'rejected' : 'restored',
    'citation': citation,
    'coverage': coverage,
    'accepted': ?accepted,
    'final': digest(work.chapters.last.body),
    'revisions': f.db.revision - base,
  };
}

Future<Json> runCase(Json cases, Json branch) async {
  final String id = branch['id'];
  final memory = id == 'private' || id == 'belief';
  final f = h7.Ferry(cases, {}, {
    'id': id,
    'grant': memory
        ? 'memory'
        : id == 'near'
        ? 'H5'
        : 'prose',
    if (memory) 'observer': '林舟',
  });
  f.open();
  try {
    f.seed();
    final row = memory || id == 'near' || id == 'short'
        ? await f.simple()
        : await _transaction(f);
    if (memory) require(!jsonEncode(f.inputs).contains('船夫'), 'observer leak');
    final decisions = <int>[];
    for (final g in f.db.authorView(book)['goals']) {
      for (final s in (g['sessions'] as List).reversed) {
        final status = f.db.checkpointStatus(
          CheckpointRef(book, g['id'], s['id']),
        );
        final int used = status['attempts'];
        require(
          used <= 10 &&
              status['budget']['held'] == 0 &&
              status['budget']['unknown'] == 0,
          'unsettled attempt',
        );
        decisions.add(used);
      }
    }
    final calls = decisions.fold<int>(0, (a, b) => a + b);
    require(
      calls == f.inputs.length &&
          calls <= 32 &&
          row['result'] == branch['result'] &&
          digest(decisions) == digest(branch['decisions']),
      'unexpected outcome $id',
    );
    return {'id': id, 'decisions': decisions, ...row};
  } finally {
    f.db.close();
  }
}

Future<void> main(List<String> args) async {
  if (args.isNotEmpty) throw const FormatException('仅支持合成作者对照');
  final cases = h7.fileJson('${h7.archive}/cases.json');
  final plan = h7.fileJson('$archive/cases.json');
  await isolated(() async {
    for (final Json branch in plan['author']) {
      stdout.writeln(jsonEncode(await runCase(cases, branch)));
    }
  });
}
