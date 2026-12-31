// H8.3: per-branch format-7 site. The only writer is the regular author and
// LibraryService transaction path. SQLite access here inspects proof objects.
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:novel_agent/novel_agent.dart';
import 'package:novel_agent/src/harness/author_window.dart';
import 'package:novel_agent/src/harness/harness.dart' show Decide;
import 'package:novel_agent/src/harness/ledger.dart' show Denied;
import 'package:novel_agent/src/harness/protocol.dart' show digest;
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../../tool/h7_retrieval_fixture.dart' show book, historical;
import '../../../tool/h8_evidence.dart' show require;
import '../../story_test.dart' show RecordingModel;
import '../../support/library_commands.dart';

List<Json> visible(Json view) => [
  for (final e in view['history'])
    ...List<Json>.from(e['observation']?['matches'] ?? []),
];

class Studio {
  Studio(this.plan, {this.limit = 16384}) {
    _open();
  }
  final Json plan;
  final int limit;
  final site = AuthorSite.create(checkpoints: true);
  late SqliteLibrary db;
  late Database sql;
  final model = RecordingModel();
  final _windows = <(String, String), AuthorWindow>{};
  final actions = <Json>[];
  final views = <Json>[];
  final _keys = <String, CheckpointRef>{};
  final _requests = <String, int>{};
  int _seq = 0;
  String next() => 'req-${++_seq}';
  Decide? _callback;
  String? blocked;

  void _open() {
    db = site.open(onOpen: (d) => sql = d, fixture: (view) => _callback!(view));
  }

  void restart() {
    final count = views.length;
    for (final w in _windows.values) {
      w.close();
    }
    db.close();
    _open();
    db.authorView(book);
    require(count == views.length, 'implicit advance');
  }

  Json goal(String root) =>
      db.authorView(book)['goals'].singleWhere((g) => g['id'] == root);
  Json draft(String session) => goal(
    _keys[session]!.goal,
  )['drafts'].singleWhere((d) => d['session'] == session);
  CheckpointRef ref(String session) => _keys[session]!;
  Json status(String session) => db.checkpointStatus(ref(session));
  Json context(String session) => jsonDecode(
    sql.select(
      'SELECT context FROM sessions WHERE work=? AND goal=? AND id=?',
      [book, ref(session).goal, session],
    ).single['context'],
  );

  Future<Json> act(String op, [Json payload = const {}]) async {
    final q = command(
      next(),
      db.revision,
      op,
      payload,
      target: CommandTarget.work(book),
    );
    final result = await LibraryService(db, model: model).executeChange(q);
    actions.add({'op': op, 'request': q.requestId, 'revision': db.revision});
    return result;
  }

  AuthorRequest request(String root, String op, Json fields, {String? id}) =>
      AuthorRequest.fromJson({
        'work': book,
        'id': id ?? next(),
        'op': op,
        'revision': db.revision,
        if (op != 'start') ...{'root': root, 'control': goal(root)['control']},
        ...fields,
      });

  Future<Json> send(AuthorRequest q, {HistorySelection? history}) async {
    final old = db.authorResult(book, q.id);
    final r = await db.author(q, history: history);
    require(
      digest(db.authorResult(book, q.id)!) == digest(r),
      'control receipt',
    );
    if (old != null) require(digest(old) == digest(r), 'changed receipt');
    final String root = r['root'];
    if (r['session'] case final String session) {
      _keys[session] = CheckpointRef(book, root, session);
    }
    actions.add({
      'op': q.op,
      'request': q.id,
      'root': root,
      'session': ?r['session'],
      'priorSession': ?q.data['session'],
      'proposal': ?r['proposal'],
      if (q.op == 'register') 'round': q.data['round'],
      if (q.op == 'register')
        'draftSession': goal(
          root,
        )['drafts'].singleWhere((d) => d['id'] == q.data['draft'])['session'],
      'revision': db.revision,
      'reused': old != null,
    });
    return r;
  }

  Future<Json> control(
    String root,
    String op, {
    Json fields = const {},
    String? id,
  }) => send(request(root, op, fields, id: id));

  AuthorRequest startRequest(
    String root, {
    String? observer,
    String text = '核实姓名，只据授权材料拟稿。',
    List<String> grants = const ['read', 'edit'],
  }) => request(root, 'start', {
    'chapter': 'c101',
    'version': 'v101',
    'start': plan['selection'][0],
    'end': plan['selection'][1],
    'text': text,
    'observer': ?observer,
    'grants': grants,
  }, id: root);

  Future<Json> start(
    String root, {
    String query = '陈默',
    String text = '核实姓名，只据授权材料拟稿。',
    int last = 2,
    String? observer,
    List<String> grants = const ['read', 'edit'],
  }) async {
    final q = startRequest(
      root,
      observer: observer,
      text: text,
      grants: grants,
    );
    final page = db.locateHistory(
      q,
      HistoryQuery(query),
      scope: historical(
        kind: observer == null ? HistoryKind.prose : HistoryKind.memory,
        first: 2,
        last: last,
        until: 100,
        aliases: {},
      ),
    );
    try {
      require(
        page.status == HistoryStatus.ok &&
            !page.more &&
            page.locations.isNotEmpty,
        'no grant: $root ${page.view}',
      );
      return await send(
        q,
        history: page.select(List.generate(page.locations.length, (i) => i)),
      );
    } finally {
      page.close();
    }
  }

  bool _live(Json c) {
    final event = sql.select(
      'SELECT max(revision) AS rev FROM events WHERE work=?',
      [book],
    ).single;
    if (event['rev'] != c['basis']['event']) return false;
    for (final p in c['history']?['pins'] ?? []) {
      if (sql
          .select(
            '''SELECT 1 FROM chapters WHERE work=? AND number=? AND
        id=? AND review=0 AND NOT EXISTS(SELECT 1 FROM impact_reviews
        WHERE work=? AND number=? AND decision IS NULL)''',
            [book, p['chapter'], p['id'], book, p['chapter']],
          )
          .isEmpty) {
        return false;
      }
    }
    final rows = sql.select(
      '''SELECT g.state,g.control,g.target,g.permission,g.selection,
      s.state AS phase,s.context,l.epoch,l.enabled FROM goals g JOIN sessions s
      ON s.work=g.work AND s.goal=g.id CROSS JOIN lab l
      WHERE g.work=? AND g.id=? AND s.id=?''',
      [book, c['root'], c['session']],
    );
    if (rows.length != 1) return false;
    final r = rows.single;
    return r['state'] == 'active' &&
        r['phase'] == 'running' &&
        r['enabled'] == 1 &&
        r['epoch'] == c['checkpoint']['epoch'] &&
        r['control'] == c['checkpoint']['control'] &&
        r['target'] == c['target'] &&
        r['permission'] == c['permission'] &&
        r['selection'] == c['selection'] &&
        digest(jsonDecode(r['context'])) == digest(c);
  }

  Future<Json> step(
    String session, {
    Decide? actor,
    Json? schedule,
    String run = 'lead',
  }) async {
    final c = context(session);
    final st = status(session);
    final window = _windows.putIfAbsent(
      (session, run),
      () => AuthorWindow(
        context: c,
        run: run,
        limit: limit,
        current: () => _live(c),
        permits: (value) => !jsonEncode(value).contains('私信暗号'),
      ),
    );
    require(_callback == null, 'concurrent driver step');
    blocked = null;
    _callback = (input) async {
      _requests.update(session, (n) => n + 1, ifAbsent: () => 1);
      try {
        return await window.decide(
          input,
          attempt: st['attempts'] + 1,
          schedule: schedule,
          actor: actor == null
              ? null
              : (view) async {
                  views.add(view);
                  return actor(view);
                },
        );
      } on Denied catch (e) {
        // A known local refusal is settled. No synthetic transport failure
        // and no unknown reservation on an aborted decision.
        blocked = e.reason;
        return {'kind': 'stop', 'text': '证据或权限校验未通过。'};
      }
    };
    try {
      final out = await db.stepCheckpoint(
        ref(session),
        token: st['token'],
        run: run,
      );
      if (blocked != null) throw Denied(blocked!);
      return out;
    } finally {
      _callback = null;
    }
  }

  Future<Json> search(String session, String term, {bool memory = false}) =>
      step(
        session,
        actor: (_) async => {
          'kind': 'tool',
          'name': memory ? 'knowledge' : 'search',
          'args': {'query': term},
        },
      );

  Json proposal(Json view, String text, {List<Json>? uses}) {
    final h = visible(view).first;
    final String quote = h['quote'];
    final sealed = text == plan['C'];
    require(
      h['source'] == 'prose' &&
          h['chapter'] == 2 &&
          (sealed
              ? quote.contains(plan['sealed'])
              : quote.contains(plan['first'])),
      'unverified claim',
    );
    return {
      'kind': 'replace',
      'text': text,
      'refs': [h['ref']],
      'uses': ?uses,
    };
  }

  Future<Json> replace(String session, String text) =>
      step(session, actor: (j) async => proposal(j, text));

  AuthorRequest registration(String session) {
    final root = ref(session).goal;
    return request(root, 'register', {
      'round': goal(root)['round'],
      'draft': draft(session)['id'],
    });
  }

  Future<Json> register(String session) => send(registration(session));

  LibraryCommand decision(
    String proposal, {
    required bool accept,
    String? id,
  }) => command(
    id ?? next(),
    db.revision,
    accept ? 'acceptProposal' : 'rejectProposal',
    {'proposalId': proposal},
    target: CommandTarget.work(book),
  );
  Future<Json> submit(LibraryCommand q) async {
    final result = await LibraryService(db).executeChange(q);
    final receipt = db.authorResult(book, q.requestId)!;
    require(
      receipt['proposal'] == q.payload['proposalId'] &&
          receipt['decision'] == q.operation &&
          db.receipt(q.requestId)!.fingerprint == q.fingerprint,
      'decision receipt',
    );
    actions.add({
      'op': q.operation,
      'request': q.requestId,
      'revision': db.revision,
      'proposal': receipt['proposal'],
      'reused': result['reused'],
    });
    return result;
  }

  Future<Json> decide(String proposal, {required bool accept}) =>
      submit(decision(proposal, accept: accept));

  List<Json> _frames(String id) => [
    for (final entry in _windows.entries)
      if (entry.key.$1 == id) ...entry.value.frames,
  ]..sort((a, b) => (a['attempt'] as int).compareTo(b['attempt']));

  Json _proof(Row row) {
    final String raw = row['content'];
    final Json p = jsonDecode(raw);
    final String session = p['session'];
    final window = _windows[(session, 'lead')]!;
    final Json manifest = window.dependencies;
    final data = draft(session);
    final c = context(session);
    final s = jsonDecode(p['selection']);
    final List sources = p['sources'];
    final List citations = p['cited'];
    final frames = _frames(session);
    final Json last = frames.last;
    final inputs = List<Json>.from(p['inputs']);
    require(
      inputs.length == frames.length && p['origin'] == '主创',
      'incomplete attempt history',
    );
    for (final (i, input) in inputs.indexed) {
      final frame = frames[i];
      require(
        input['action'] == frame['attempt'] &&
            input['run'] == frame['run'] &&
            input['status'] == 'settle' &&
            input['units'] == frame['outer'],
        'attempt ledger mismatch',
      );
    }
    final original = plan['original'] as String;
    final String full = original.replaceRange(
      s['start'],
      s['end'],
      p['fragment'],
    );
    require(
      row['proof'] == sha256.convert(utf8.encode(raw)).toString() &&
          row['id'] == p['id'] &&
          p['id'] == digest([digest(c), p['journal'], p['fragment']]) &&
          p['binding'] == digest(c) &&
          p['journal'] == row['hash'] &&
          c.entries.every((e) => jsonEncode(p[e.key]) == jsonEncode(e.value)) &&
          digest(p['dependencies']) == digest(sources) &&
          sources.length == manifest['sources'].length &&
          p['full'] == digest(full) &&
          p['fragment'] == last['decision']['text'] &&
          s['text'] == original.substring(s['start'], s['end']) &&
          p['attempt'] == last['attempt'] &&
          last['kind'] == 'replace' &&
          row['session'] == session &&
          row['goal'] == p['root'] &&
          p['root'] == ref(session).goal,
      'draft or journal mismatch',
    );
    for (final (i, source) in sources.indexed) {
      final Json expected = Map.of(manifest['sources'][i])
        ..remove('sequence')
        ..remove('ref');
      if (source['source'] == 'prose') expected['id'] = 'c${source['chapter']}';
      require(digest(expected) == digest(source), 'dependency lost');
    }
    require(
      digest(last['refs']) == digest([for (final x in citations) x['ref']]),
      'wrong refs',
    );
    for (final Json pin in citations) {
      final index = (manifest['sources'] as List).indexWhere(
        (s) => s['ref'] == pin['ref'],
      );
      require(
        index >= 0 &&
            last['visible'].contains(pin['ref']) &&
            digest(pin) ==
                digest(<String, dynamic>{...sources[index], 'ref': pin['ref']}),
        'foreign pin',
      );
    }
    final List reports = p['reports'];
    require(reports.length == manifest['reports'].length, 'lost report');
    for (final (i, r) in reports.indexed) {
      final expected = manifest['reports'][i];
      require(
        r['run'] == expected['run'] &&
            digest(r['use']) == digest(expected['use']) &&
            expected['digest'] ==
                digest({
                  'kind': 'report',
                  'text': r['text'],
                  'refs': [],
                  'counterRefs': [],
                  'gaps': [],
                }),
        'report misattribution',
      );
    }
    if (data['proposal'] != null) {
      final a = sql.select('SELECT * FROM registration WHERE work=? AND id=?', [
        book,
        data['proposal'],
      ]).single;
      require(
        a['proof'] == row['proof'] &&
            a['draft'] == row['id'] &&
            db.authorResult(book, a['request'])!['draft'] == row['id'],
        'wrong registration',
      );
    }
    return {
      for (final k in [
        'root',
        'session',
        'target',
        'permission',
        'revision',
        'attempt',
        'fragment',
        'full',
        'sources',
        'cited',
        'reports',
      ])
        k: p[k],
      'selection': s,
      for (final k in ['proposal', 'status', 'valid']) k: data[k],
    };
  }

  Json audit() {
    final sessions = <Json>[];
    final cost = <String, int>{};
    for (final e in _keys.entries) {
      final c = context(e.key);
      final frames = _frames(e.key);
      final state = status(e.key);
      require(
        frames.length == _requests[e.key] ||
            frames.isEmpty && !_requests.containsKey(e.key),
        'missing callback',
      );
      require(
        frames.length == state['attempts'] &&
            frames.length <= c['limit'] &&
            c['limit'] <= 10 &&
            state['budget']['unknown'] == 0 &&
            state['budget']['held'] == 0 &&
            state['budget']['tools'] >= 0 &&
            c['checkpoint']['until'] - c['checkpoint']['start'] == 10000,
        'invalid cost ${e.key} $state ${frames.length}',
      );
      cost.update(
        c['root'],
        (v) => v + frames.length,
        ifAbsent: () => frames.length,
      );
      final w = _windows[(e.key, 'lead')];
      sessions.add({
        for (final k in [
          'root',
          'session',
          'parent',
          'target',
          'permission',
          'grants',
          'observer',
          'instruction',
        ])
          k: c[k],
        'frames': frames,
        'scope':
            w?.scope ?? {'kind': 'none', 'first': 0, 'last': 0, 'until': 0},
        'extra': w == null || frames.isEmpty ? 0 : w.usage['attempts'],
      });
    }
    require(cost.values.every((n) => n <= 32), 'goal exhausted');
    return {
      'sessions': sessions,
      'drafts': [
        for (final row in sql.select(
          '''SELECT m.*,o.content,l.hash FROM manuscripts m
      JOIN objects o ON o.hash=m.proof JOIN checkpoint_links l ON l.session=m.session
      AND l.goal=m.goal AND l.work=m.work ORDER BY m.rowid''',
        ))
          _proof(row),
      ],
      'actions': actions,
    };
  }
}
