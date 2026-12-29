part of 'sqlite_library.dart';

const _invalidDraft = LibraryFailure('draft_conflict', '稿件、授权或依据已变化，请刷新后重新查证。');
const _requestConflict = LibraryFailure('request_conflict', '请求编号已被占用。');

extension AuthorChanges on SqliteLibrary {
  Json _one(String sql, List<Object?> args) {
    final row = _db.select(sql, args).firstOrNull;
    if (row == null) throw _invalidDraft;
    return {...row};
  }

  void _labOnly() {
    if (!authorLab) throw const LibraryFailure('disabled', '此库未开放合成实验。');
  }

  Json get _lab => _one('SELECT * FROM lab', []);
  Json _goal(String w, String root) =>
      _one('SELECT * FROM goals WHERE work=? AND id=?', [w, root]);
  Json _authorSession(String w, String root, String id) => _one(
    'SELECT * FROM sessions WHERE work=? AND goal=? AND id=?',
    [w, root, id],
  );
  void _expected(int r) {
    if (revision != r) throw _sourceChanged;
  }

  // Lock-time manifest. Check the complete set of heads, including restore
  // events, and versioned projections that can change without a new revision.
  Json _basis(String w, String chapter) {
    final int n = _one('SELECT number FROM chapters WHERE work=? AND id=?', [
      w,
      chapter,
    ])['number'];
    List<List> rows(String query) => [
      for (final r in _db.select(query, [w])) r.values.toList(),
    ];
    return {
      'library': _lab['id'],
      'work': w,
      'chapter': chapter,
      'number': n,
      'heads': rows(
        'SELECT id,head FROM chapters WHERE work=? ORDER BY number',
      ),
      'event': rows(
        'SELECT max(revision) FROM events WHERE work=?',
      ).single.first,
      'links': rows('SELECT links,memory FROM works WHERE id=?').single,
      'memory': digest(
        rows(
          'SELECT number,node FROM active_nodes WHERE work=? ORDER BY number',
        ),
      ),
      'plans': digest(
        rows(
          "SELECT version,data FROM plans WHERE work=? AND status='selected' ORDER BY version",
        ),
      ),
      'summaries': digest(
        rows(
          'SELECT source,id FROM summary_picks WHERE work=? ORDER BY source',
        ),
      ),
      'policy': _policyKey(w, n, _concealed(w, n)),
    };
  }

  Selection _selection(String w, Json pin) {
    final s = Selection(
      w,
      pin['chapter'],
      pin['version'],
      body(w, pin['chapter'], pin['version']),
      pin['start'],
      pin['end'],
    );
    if (digest(s.visible) != digest(pin) ||
        _one('SELECT head FROM chapters WHERE work=? AND id=?', [
              w,
              s.chapter,
            ])['head'] !=
            s.version) {
      throw _invalidDraft;
    }
    return s;
  }

  bool _dynamic(String w, String id) {
    final row = _one(
      'SELECT kind,origin FROM proposals WHERE work=? AND id=?',
      [w, id],
    );
    final registered = _db.select(
      'SELECT 1 FROM registration WHERE work=? AND id=?',
      [w, id],
    ).isNotEmpty;
    if (row['kind'] == 'ordinary' && row['origin'] == null && !registered) {
      return false;
    }
    if (row['kind'] != 'dynamic' || row['origin'] != id) throw _invalidDraft;
    return true;
  }

  ({Json proof, Json draft, String body}) _validateDraft(
    String w,
    String root,
    String id,
  ) {
    final g = _goal(w, root);
    final d = _one(
      'SELECT * FROM manuscripts WHERE work=? AND goal=? AND id=?',
      [w, root, id],
    );
    final Json proof = _json(_get(d['proof'], '工作稿'));
    final run = _authorSession(w, root, d['session']);
    if (g['state'] != 'active' ||
        run['state'] != 'done' ||
        proof['id'] != id ||
        proof['session'] != run['id'] ||
        proof['root'] != root ||
        proof['target'] != g['target'] ||
        proof['permission'] != g['permission'] ||
        proof['selection'] != g['selection'] ||
        proof['binding'] == null ||
        proof['attempt'] == null) {
      throw _invalidDraft;
    }
    final s = _selection(w, _json(g['selection']));
    if (digest(_basis(w, s.chapter)) != digest(proof['basis'])) {
      throw _invalidDraft;
    }
    for (final hit in proof['sources']) {
      final ref = _one(
        'SELECT id,head FROM chapters WHERE work=? AND number=?',
        [w, hit['chapter']],
      );
      final String source = hit['version'];
      if (ref['id'] != hit['id'] ||
          ref['head'] != source ||
          hit['chapter'] >= proof['basis']['number']) {
        throw _invalidDraft;
      }
      final text = body(w, hit['id'], source);
      if (digest(text.substring(hit['start'], hit['end'])) != hit['digest']) {
        throw _invalidDraft;
      }
    }
    final full = s.replace(proof['fragment']);
    if (full.trim().isEmpty ||
        full == s.body ||
        digest(full) != proof['full']) {
      throw _invalidDraft;
    }
    return (proof: proof, draft: d, body: full);
  }

  Json _businessReceipt(String id, String fp, String work, Json result) {
    _advance(revision);
    _receipt(
      id,
      BoundReceipt(
        fingerprint: fp,
        revision: revision,
        target: CommandTarget.work(work),
      ),
    );
    final data = {
      'request': id,
      'work': work,
      'committed': revision,
      ...result,
    };
    _db.execute('INSERT INTO author_results VALUES(?,?)', [
      id,
      jsonEncode(data),
    ]);
    return data;
  }

  Json _savedResult(String id) => _json(
    _one('SELECT data FROM author_results WHERE request=?', [id])['data'],
  );

  Json _register(AuthorRequest q) {
    final j = q.data, w = q.work;
    final old = receipt(q.id);
    if (old != null) {
      if (old.fingerprint != q.fingerprint || old.target.workId != w) {
        throw _requestConflict;
      }
      return _savedResult(q.id);
    }
    if (_db.select('SELECT 1 FROM memory_runs WHERE request=?', [
      q.id,
    ]).isNotEmpty) {
      throw _requestConflict;
    }
    _expected(j['revision']);
    final root = j['root'], g = _goal(w, root);
    if (_lab['enabled'] != 1 ||
        g['control'] != j['control'] ||
        g['round'] != j['round'] ||
        _db.select(
          'SELECT 1 FROM registration WHERE work=? AND ((goal=? AND round=?) OR draft=?)',
          [w, root, g['round'], j['draft']],
        ).isNotEmpty) {
      throw _invalidDraft;
    }
    final candidate = _validateDraft(w, root, j['draft']);
    final proof = candidate.proof;
    final String chapter = proof['basis']['chapter'];
    final id = 'proposal-${revision + 1}';
    final p = Proposal(
      id: id,
      chapterId: chapter,
      title: _one('SELECT title FROM chapters WHERE work=? AND id=?', [
        w,
        chapter,
      ])['title'],
      body: candidate.body,
      baseHeads: {
        for (final pair in proof['basis']['heads']) pair.first: pair.last,
      },
      baseRevision: proof['revision'],
      status: 'pending',
      provider: 'fixture/h4',
      context: {
        'selection': _json(g['selection']),
        'manuscript': j['draft'],
        'proof': candidate.draft['proof'],
      },
      usage: {},
    );
    final item = WorkProposal(
      workId: w,
      proposal: p,
      documents: [],
      discussionSource: null,
    );
    final object = _put(jsonEncode(_pack(item.toJson())));
    final summary = {
      ...p.toJson(),
      'baseHeads': {chapter: p.baseHeads[chapter]},
      'context': {},
    }..remove('body');
    final result = _businessReceipt(q.id, q.fingerprint, w, {
      'proposal': id,
      'draft': j['draft'],
      'root': root,
    });
    _db.execute('INSERT INTO registration VALUES(?,?,?,?,?,?,?,?,?)', [
      w,
      id,
      root,
      g['round'],
      j['draft'],
      candidate.draft['proof'],
      object,
      q.id,
      revision,
    ]);
    _db.execute("INSERT INTO proposals VALUES(?,?,?,?,?,?,'dynamic',?)", [
      w,
      id,
      'pending',
      jsonEncode(summary),
      object,
      _put(p.body),
      id,
    ]);
    return result;
  }

  // All author surfaces, including the existing proposal list, converge here.
  Json? authorDecision(LibraryCommand c) {
    _labOnly();
    final w = c.target.workId!, id = c.payload['proposalId'] as String;
    return _transaction(() {
      final old = receipt(c.requestId);
      if (old != null) {
        if (old.fingerprint != c.fingerprint) throw _requestConflict;
        return {'reused': true};
      }
      checkRunId(c);
      _expected(c.expectedRevision);
      if (!_dynamic(w, id)) return null;
      final row = _one(
        "SELECT * FROM proposals WHERE work=? AND id=? AND status='pending'",
        [w, id],
      );
      final accept = c.operation == 'acceptProposal';
      final Json result = {'proposal': id, 'decision': c.operation};
      if (accept) {
        final reg = _one('SELECT * FROM registration WHERE work=? AND id=?', [
          w,
          id,
        ]);
        final g = _goal(w, reg['goal']);
        final saved = _savedResult(reg['request']);
        final prior = receipt(reg['request']);
        if (g['round'] != reg['round'] ||
            reg['root'] != row['root'] ||
            prior?.revision != reg['rev'] ||
            prior?.target.workId != w ||
            saved['request'] != reg['request'] ||
            saved['work'] != w ||
            saved['proposal'] != id ||
            saved['draft'] != reg['draft'] ||
            saved['root'] != reg['goal'] ||
            saved['committed'] != reg['rev']) {
          throw _invalidDraft;
        }
        final candidate = _validateDraft(w, reg['goal'], reg['draft']);
        final p = proposal(w, id).proposal;
        if (reg['proof'] != candidate.draft['proof'] ||
            p.context['proof'] != reg['proof'] ||
            p.chapterId != candidate.proof['basis']['chapter'] ||
            p.body != candidate.body ||
            _get(row['candidate'], '候选') != candidate.body) {
          throw _invalidDraft;
        }
        _editChapter(c, approvedBody: candidate.body, chapter: p.chapterId);
        result['version'] = 'version-${revision + 1}';
      }
      _db.execute('UPDATE proposals SET status=? WHERE work=? AND id=?', [
        accept ? 'accepted' : 'rejected',
        w,
        id,
      ]);
      _businessReceipt(c.requestId, c.fingerprint, w, result);
      return {'reused': false};
    });
  }
}
