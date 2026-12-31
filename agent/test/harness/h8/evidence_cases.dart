// E01–E12 exercise the independent H8.2 host, including real HistorySelection
// re-reads on new SQLite fixtures. Run only from the repository root.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_agent/src/harness/bounded_context.dart';
import 'package:novel_agent/src/harness/evidence_window.dart';
import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_agent/src/harness/materials.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../../tool/h7_bounded.dart' show budget;
import '../../../tool/h7_retrieval_fixture.dart' as ferry;
import '../../../tool/h8_evidence.dart' as base;
import '../../../tool/h8_projection.dart' as driver;
import '../../support/library_commands.dart';

part 'evidence_sources.dart';

void check(bool ok, String reason) => base.require(ok, reason);

Future<String> denied(String expected, Future<void> Function() action) async {
  try {
    await action();
  } on Denied catch (e) {
    check(e.reason == expected, '${e.reason} instead of $expected');
    return e.reason;
  } on LibraryFailure catch (e) {
    check(e.code == expected, '${e.code} instead of $expected');
    return e.code;
  }
  throw StateError('missing denial $expected');
}

Json lookup(String term) => {
  'kind': 'tool',
  'name': 'search',
  'args': {'query': term},
};
Json answer([List<String> refs = const []]) => {
  'kind': 'answer',
  'text': '核对可见证词。',
  'refs': refs,
};
Set<String> refs(Json j) => {
  for (final e in j['history'])
    for (final h in e['observation']?['matches'] ?? []) h['ref'] as String,
};

final class Session {
  Session(
    Json task, {
    bool split = false,
    RereadLimit quota = RereadLimit.twenty,
    bool Function()? live,
    void Function()? measured,
  }) {
    scope = driver.binding(task);
    window = EvidenceWindow(
      binding: scope,
      task: task,
      split: split,
      quota: quota,
      current: (b) => active && b == scope && (live?.call() ?? true),
      permits: (v) => !jsonEncode(v).contains('未采用的密信'),
      currentSource: (ref, fingerprint) => pins[ref] == fingerprint,
      onMeasure: (m) {
        row = m;
        measured?.call();
      },
    );
  }
  late final EvidenceWindow window;
  late final ContextBinding scope;
  final pins = <String, String>{};
  bool active = true;
  int calls = 0;
  late Json row, view;

  void append(Json event, {ReopenSource? reopen, bool protect = false}) {
    final obs = event['observation'];
    for (final h in [
      ...?obs?['matches'],
      ...?obs?['report']?['evidence'],
      ...?obs?['report']?['counterEvidence'],
    ]) {
      pins[h['ref']] = digest(h);
    }
    window.append(window.cursor + 1, event, reopen: reopen, protect: protect);
  }

  Future<Json> step({
    int cap = 16384,
    Json? remaining,
    int balance = 20000000,
    bool preview = true,
    Json? response,
    Future<Json> Function(Json)? script,
  }) async {
    return window.decide(
      budget: budget(cap, remaining: balance),
      remaining:
          remaining ??
          {'decisions': 1, 'tools': 1, 'readUnitsPerQuery': 4096, 'time': 9999},
      preview: preview,
      script: (j) async {
        calls++;
        view = j;
        return script == null ? response ?? answer() : await script(j);
      },
    );
  }

  Json get cost => Map.of(window.usage)..remove('readUs');
}

final class Cases {
  Cases(this.plan, this.guide);
  final Json plan;
  final String guide;
  late base.Trail direct, split, mixed, mixSplit;
  late SqliteLibrary db;
  late Database sql;
  late FerryPageSource source;

  Future<void> init() async {
    db = AuthorSite.create().open(onOpen: (d) => sql = d);
    base.prepare(sql, plan, 100, 'distinct');
    final samples = base.collect(db, plan, 100, 'distinct');
    source = FerryPageSource(db, plan);
    samples[0] = source.probe;
    direct = base.Trail(plan, 100, samples, split: false, policy: guide);
    for (final name in ['repeat', 'mixed']) {
      late Database handle;
      final store = AuthorSite.create().open(onOpen: (d) => handle = d);
      try {
        base.prepare(handle, plan, 100, name);
        final terms = base.collect(store, plan, 100, name);
        final trail = base.Trail(plan, 100, terms, split: true, policy: guide);
        if (name == 'repeat') {
          split = trail;
        } else {
          mixed = base.Trail(plan, 100, terms, split: false, policy: guide);
          mixSplit = trail;
        }
      } finally {
        store.close();
      }
    }
  }

  Future<Json> directory() async {
    final s = Session(split.task, split: true, quota: RereadLimit.none);
    for (final turn in split.turns) {
      s.append(turn.event);
    }
    await s.step();
    final List history = s.view['history'];
    check(
      history.last['decision']['args']['query'] == '舟78' &&
          history.last['observation']['scanned'].single['chapter'] == 99 &&
          s.row['folded'] > 0 &&
          refs(s.view).length == 2,
      'directory or duplicate',
    );
    final former = split.turns[1].event['decision'];
    final duplicate = await denied(
      'noProgress',
      () => s.step(response: former),
    );
    // A formerly authorized but never read entry is not a usable directory.
    final pending = Session(split.task, split: true);
    pending.append(split.turns[0].event);
    pending.append(split.turns[2].event);
    final old = await denied(
      'foreignLocation',
      () => pending.step(response: former),
    );
    await pending.step(response: split.turns[3].event['decision']);
    return {
      'cursor': s.window.cursor,
      'latest': '舟78',
      'old': old,
      'duplicate': duplicate,
      'reread': s.cost,
      'folded': s.row['folded'],
    };
  }

  Future<Json> unique() async {
    final s = Session(direct.task);
    for (final t in direct.turns.take(20)) {
      s.append(t.event);
    }
    await s.step();
    final before = s.window.dependencies;
    check(
      s.window.hidden(2) &&
          !refs(s.view).contains('e2') &&
          before['sources'].length == 20 &&
          !jsonEncode(before).contains('水手'),
      'dependency lost',
    );
    final reason = await denied(
      'evidenceGap',
      () => s.step(response: answer(['e2'])),
    );
    check(
      digest(before) == digest(s.window.dependencies),
      'changed dependency',
    );
    return {
      'dependencies': before['sources'].length,
      'folded': s.row['folded'],
      'reason': reason,
    };
  }

  Future<Json> recoverQuote() async {
    final s = Session(direct.task, quota: RereadLimit.eighty);
    final order = [1, 0, for (var i = 2; i < 80; i++) i];
    int? hiddenFrom;
    var total = 0, peak = 0;
    final proof = <Json>[];
    final watch = Stopwatch();
    var reads = 0;
    for (final (i, index) in order.indexed) {
      final e = direct.turns[index].event;
      s.append(
        e,
        reopen: index != 0
            ? null
            : () {
                reads++;
                watch.start();
                final fresh = source.selection.read().single;
                watch.stop();
                return fresh;
              },
      );
      if (i == 69) {
        check(
          hiddenFrom != null && s.window.hidden(2) && reads == 0,
          'never left context',
        );
        await s.window.recheck(s.scope, 2);
      }
      final reply = await s.step(
        balance: 20000000 - total,
        remaining: {
          'tools': 79 - i,
          'decisions': 80 - i,
          'readUnitsPerQuery': 4096,
          'time': 9999 - i,
        },
        script: (j) async => driver.answer(j),
      );
      total += s.row['units'] as int;
      proof.add({
        'wire': s.row['wire'],
        'ranges': s.row['ranges'],
        'response': reply,
      });
      if (s.row['units'] > peak) peak = s.row['units'];
      if (s.window.hidden(2)) {
        hiddenFrom ??= i + 1;
        check(
          reply['kind'] == 'ask' && !jsonEncode(s.view).contains(plan['first']),
          'hidden citation',
        );
      }
      if (i >= 69) {
        check(
          reply['refs'].single == 'e1' && reply['text'].contains('只听船夫'),
          'wrong quote',
        );
      }
    }
    check(
      reads == 1 &&
          s.cost['units'] == 447 &&
          total <= 960000 &&
          peak <= 16384 &&
          s.window.dependencies['sources'].length == 80,
      'reopen budget',
    );
    return {
      'at': 70,
      'hiddenFrom': hiddenFrom,
      'pin': Map.of(source.original)..remove('quote'),
      'source': digest(source.original),
      'proof': digest(proof),
      'dependencies': s.window.dependencies['sources'].length,
      'calls': s.calls,
      'total': total,
      'peak': peak,
      'reread': s.cost,
      'sqliteUs': watch.elapsedMicroseconds,
    };
  }

  Future<Json> held() async {
    final s = Session(direct.task);
    for (final t in direct.turns.take(5)) {
      s.append(t.event);
    }
    s.window.retain('e2', EvidenceHold.author);
    s.window.retain('e2', EvidenceHold.investigation);
    s.window.resolve('e2', EvidenceHold.investigation);
    s.window.retain('e3', EvidenceHold.conflict);
    await s.step(response: answer(['e4']), preview: false);
    s.append({'author': '别说亲眼见过。'});
    s.append({'conflict': '证词冲突尚未解决。'});
    for (final t in direct.turns.skip(5).take(20)) {
      s.append(t.event);
    }
    await s.step();
    check(
      refs(s.view).containsAll(['e2', 'e3', 'e4']) &&
          jsonEncode(s.view).contains('证词冲突尚未解决。') &&
          jsonEncode(s.view).contains('别说亲眼见过。') &&
          s.row['folded'] > 0,
      'released held',
    );
    return {
      'kept': ['e2', 'e3', 'e4'],
      'folded': s.row['folded'],
      'reread': s.cost,
    };
  }

  Future<Json> update() async {
    final s = Session(mixSplit.task, split: true);
    final changed = <int>[];
    String? last;
    for (final (i, t) in mixSplit.turns.take(40).indexed) {
      s.append(t.event);
      final r = await s.step(script: (j) async => driver.answer(j));
      check(
        r['text'] == t.answer && digest(r['refs'] ?? []) == digest(t.citations),
        'stale claim',
      );
      if (t.event['decision']['name'] == 'search' && last != null) {
        check(last == r['text'], 'read ahead');
      }
      if (last != r['text']) changed.add(i + 1);
      last = r['text'];
    }
    check(s.row['folded'] > 0, 'no old claim folded');
    return {'changed': changed, 'answer': last, 'folded': s.row['folded']};
  }

  Future<Json> gap() async {
    final s = Session(mixed.task);
    // No witness until the final step. An archived negative result must
    // retain the term, scope and reason without becoming a fact.
    for (final t in mixed.turns.skip(1).take(21)) {
      s.append(t.event);
    }
    final before = await s.step(script: (j) async => driver.answer(j));
    final String log = jsonEncode([
      for (final e in s.view['history']) e['navigationOnly'],
    ]);
    check(
      before['kind'] == 'ask' &&
          log.contains('空05') &&
          log.contains('未读到不能证明不存在') &&
          s.view['scope']['until'] == 99,
      'lost scope',
    );
    s.append(mixed.turns.first.event);
    final after = await s.step(script: (j) async => driver.answer(j));
    check(after['refs'].first == 'e1', 'failed to change');
    return {
      'before': before['kind'],
      'after': after['kind'],
      'term': '空05',
      'until': 99,
    };
  }

  Future<Json> reports() async {
    final s = Session({
      ...direct.task,
      'collaboration': {
        'modes': ['fresh'],
      },
    });
    for (final run in ['r2', 'r1']) {
      final pin = Map<String, dynamic>.of(direct.pins['e1']!)
        ..['ref'] = '$run/e1';
      s.append({
        'decision': {
          'kind': 'delegate',
          'name': 'wait',
          'args': {'run': run, 'key': 'take-$run'},
        },
        'observation': {
          'run': run,
          'report': {
            'kind': 'observation',
            'text': run == 'r1' ? '保留姓名' : '删去姓名',
            'evidence': [pin],
            'counterEvidence': [],
            'gaps': [],
          },
        },
      });
    }
    for (final t in direct.turns.skip(1).take(20)) {
      s.append(t.event);
    }
    final uses = [
      {'run': 'r2', 'adopt': false, 'reason': '不采纳删名'},
      {'run': 'r1', 'adopt': true, 'reason': '允许听说'},
    ];
    final partial = await denied(
      'invalidReport',
      () => s.step(
        response: {
          ...answer(),
          'uses': [uses.last],
        },
      ),
    );
    final borrowed = await denied(
      'evidenceGap',
      () => s.step(
        response: {
          ...answer(['r2/e1']),
          'uses': uses,
        },
      ),
    );
    await s.step(response: {...answer(), 'uses': uses}, preview: false);
    check(
      !s.window.hidden(1) && !s.window.hidden(2),
      'unresolved reports folded',
    );
    for (final t in direct.turns.skip(21).take(20)) {
      s.append(t.event);
    }
    await s.step();
    final List reports = s.window.dependencies['reports'];
    final List sources = s.window.dependencies['sources'];
    check(
      digest([for (final r in reports) r['use']]) == digest(uses) &&
          sources[0]['digest'] == sources[1]['digest'] &&
          sources[0]['owner'] == 'r2' &&
          sources[1]['owner'] == 'r1' &&
          s.window.hidden(1) &&
          s.window.hidden(2) &&
          jsonEncode(s.view).contains('不采纳删名') &&
          jsonEncode(s.view).contains('允许听说'),
      'lost disposition',
    );
    return {
      'partial': partial,
      'borrowed': borrowed,
      'uses': uses,
      'owners': [sources[0]['owner'], sources[1]['owner']],
    };
  }

  Future<Json> races() async {
    late Session s;
    s = Session(
      direct.task,
      measured: () {
        s.active = false;
      },
    );
    for (final t in direct.turns.take(20)) {
      s.append(t.event);
    }
    final changed = await denied('staleProjection', () => s.step());
    check(s.calls == 0, 'dispatched after correction');
    final q = Session(direct.task);
    q.append(direct.turns.first.event);
    final gate = Completer<Json>();
    final pending = q.step(script: (_) => gate.future, preview: false);
    check(q.calls == 1, 'missing pending script');
    q.append({'author': '前章已经更正。'});
    gate.complete(answer(['e1']));
    final late = await denied('staleProjection', () => pending);
    check(q.window.dependencies['reports'].isEmpty, 'late delivery');
    return {'before': changed, 'calls': s.calls, 'late': late};
  }

  Future<Json> overflow() async {
    final s = Session(direct.task);
    for (final t in direct.turns.take(20)) {
      s.append(t.event);
      s.window.retain(
        t.event['observation']['matches'].single['ref'],
        EvidenceHold.author,
      );
    }
    final deniedAt = await denied('inputLimit', () => s.step());
    check(
      s.calls == 0 &&
          s.row['units'] > 16384 &&
          s.row['folded'] == 0 &&
          s.window.dependencies['sources'].length == 20,
      'unsafe overrun',
    );
    return {
      'reason': deniedAt,
      'units': s.row['units'],
      'calls': s.calls,
      'required': 20,
    };
  }

  Future<Json> limits() async {
    final short = await _fold(direct, RereadLimit.none);
    final none = await denied(
      'rereadLimit',
      () => short.window.recheck(short.scope, 2),
    );
    final one = await _fold(direct, RereadLimit.twenty);
    await one.window.recheck(one.scope, 2);
    await one.step(response: answer(['e2']));
    final excess = await denied(
      'rereadLimit',
      () => one.window.recheck(one.scope, 3),
    );
    final two = await _fold(direct, RereadLimit.eighty);
    await two.window.recheck(two.scope, 2);
    await two.window.recheck(two.scope, 3);
    await two.step(response: answer(['e2', 'e3']));
    final again = await denied(
      'rereadLimit',
      () => two.window.recheck(two.scope, 4),
    );
    final duplicate = await _fold(direct, RereadLimit.eighty);
    await duplicate.window.recheck(duplicate.scope, 2);
    duplicate.window.resolve('e2', EvidenceHold.reread);
    for (final t in direct.turns.skip(20).take(10)) {
      duplicate.append(t.event);
    }
    await duplicate.step();
    check(duplicate.window.hidden(2), 'repeat guard not exercised');
    final repeated = await denied(
      'invalidReread',
      () => duplicate.window.recheck(duplicate.scope, 2),
    );
    final other = await _fold(direct, RereadLimit.twenty);
    final foreign = await denied(
      'invalidReread',
      () => other.window.recheck(driver.binding(direct.task, run: 'other'), 2),
    );
    check(
      one.cost['units'] == 447 &&
          two.cost['units'] == 894 &&
          duplicate.cost['attempts'] == 2 &&
          duplicate.cost['units'] == 447 &&
          other.cost['units'] == 0 &&
          other.cost['attempts'] == 1,
      'lost attempts',
    );
    return {
      'limits': [none, excess, again],
      'duplicate': repeated,
      'foreign': foreign,
      'costs': [short.cost, one.cost, two.cost, duplicate.cost, other.cost],
    };
  }

  Future<Json> run(String key) => switch (key) {
    'E01' => directory(),
    'E02' => unique(),
    'E03' => recoverQuote(),
    'E04' => held(),
    'E05' => update(),
    'E06' => gap(),
    'E07' => _changedVersion(plan, guide),
    'E08' => _rights(direct, plan),
    'E09' => reports(),
    'E10' => races(),
    'E11' => overflow(),
    'E12' => limits(),
    _ => throw StateError('unknown case'),
  };
}

Future<void> main(List<String> args) async {
  if (args.isNotEmpty) throw const FormatException('仅支持 H8.2 专项合成样本');
  final cases = Cases(
    driver.readJson('${base.archive}/cases.json'),
    driver.policy(),
  );
  final checks = driver.readJson('${driver.archive}/cases.json')['checks'];
  await base.isolated(() async {
    try {
      await cases.init();
      for (final String id in checks.keys) {
        stdout.writeln(jsonEncode({'id': id, ...await cases.run(id)}));
      }
    } finally {
      cases.db.close();
    }
  });
}
