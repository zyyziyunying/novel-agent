part of 'sqlite_library.dart';

extension LibraryChanges on SqliteLibrary {
  void _insertVersion(
    String work,
    String chapter,
    TextVersion version,
    int seq,
    String? parent,
  ) {
    _db.execute(
      authorLab
          ? 'INSERT INTO versions VALUES(?,?,?,?,?,?,?,?)'
          : 'INSERT INTO versions VALUES(?,?,?,?,?,?,?)',
      [
        work,
        chapter,
        version.id,
        seq,
        parent,
        _put(version.body),
        version.body.trim().isEmpty ? 1 : 0,
        if (authorLab) version.body.length,
      ],
    );
  }

  void _changed(
    String work,
    String chapter,
    int number,
    String head,
    int revision,
    String operation,
    String? request,
  ) {
    _db.execute(
      'INSERT INTO events VALUES(?,?,(SELECT max(revision) FROM events WHERE work=? AND revision<?),?,?,?,?)',
      [work, revision, work, revision, chapter, head, operation, request],
    );
    if (operation != 'import') {
      _invalidate(work, number);
      if (operation != 'restoreVersion') {
        _bindPlans(work, chapter, head, number);
      }
    }
    final pending =
        _db.select(
              "SELECT min(firstChapter) AS start FROM tasks WHERE work=? AND status='pending'",
              [work],
            ).single['start']
            as int?;
    _db.execute(
      "UPDATE tasks SET status='superseded' WHERE work=? AND status='pending' AND revision<?",
      [work, revision],
    );
    _db.execute("INSERT OR IGNORE INTO tasks VALUES(?,?,?,'pending')", [
      work,
      revision,
      pending != null && pending < number ? pending : number,
    ]);
  }

  void _advance(int expected) {
    if (revision != expected) throw const LibraryRepositoryConflict();
    _db.execute('UPDATE state SET revision=revision+1');
  }

  void _receipt(String id, BoundReceipt r) => _db.execute(
    'INSERT INTO receipts VALUES(?,?)',
    [id, jsonEncode(r.toJson())],
  );

  // A single chapter edit does not construct a workspace or enumerate history.
  bool edit(LibraryCommand command, String fingerprint) => _transaction(() {
    final prior = receipt(command.requestId);
    if (prior != null) {
      if (prior.fingerprint != fingerprint) {
        throw const LibraryFailure('request_conflict', '同一个请求编号不能用于不同操作。');
      }
      return true;
    }
    if (revision != command.expectedRevision) {
      throw const LibraryFailure('version_conflict', '工作区已发生变化，请刷新后重新操作。');
    }
    if (command.operation == 'saveDocument') {
      _publish(command);
    } else {
      _editChapter(command);
    }
    _advance(command.expectedRevision);
    _receipt(
      command.requestId,
      BoundReceipt(
        fingerprint: fingerprint,
        revision: command.expectedRevision + 1,
        target: command.target,
      ),
    );
    return false;
  });

  void _publish(LibraryCommand command) {
    final library = command.target.libraryId!;
    final id = command.payload['documentId'];
    final work = command.target.workId;
    final v = KnowledgeVersion.fromJson(command.payload['version']);
    if (_db.select('SELECT 1 FROM libraries WHERE id=?', [library]).isEmpty ||
        work != null &&
            _db.select('SELECT 1 FROM works WHERE id=?', [work]).isEmpty) {
      throw const LibraryFailure('target_missing', '请求指定的目标不存在。');
    }
    final old = _db.select(
      'SELECT head FROM documents WHERE library=? AND id=?',
      [library, id],
    ).firstOrNull;
    if (old?['head'] != command.payload['expectedVersionId'] ||
        _db.select(
          'SELECT 1 FROM knowledge WHERE library=? AND document=? AND id=?',
          [library, id, v.id],
        ).isNotEmpty) {
      throw const LibraryFailure('version_conflict', '资料版本已改变，请刷新后重新操作。');
    }
    for (final source in v.provenance.sources.whereType<DiscussionSource>()) {
      final d = _db.select(
        'SELECT data FROM discussions WHERE work=? AND id=?',
        [source.workId, source.discussionId],
      ).firstOrNull;
      if (d == null ||
          !Discussion.fromJson(
            _json(d['data']),
          ).messages.any((m) => m.id == source.messageId)) {
        throw const LibraryFailure('invalid_reference', '资料包含不存在的来源或关联。');
      }
    }
    _db.execute('INSERT INTO knowledge VALUES(?,?,?,?)', [
      library,
      id,
      v.id,
      jsonEncode(v.toJson()),
    ]);
    _db.execute(
      'INSERT INTO documents VALUES(?,?,?) ON CONFLICT(library,id) DO UPDATE SET head=excluded.head',
      [library, id, v.id],
    );
    _db.execute('UPDATE state SET resources=revision+1');
  }

  void _editChapter(
    LibraryCommand command, {
    String? approvedBody,
    String? chapter,
  }) {
    final work = command.target.workId!;
    final id = chapter ?? command.payload['chapterId'] as String;
    if (_db.select('SELECT 1 FROM works WHERE id=?', [work]).isEmpty) {
      throw const LibraryFailure('target_missing', '请求指定的目标不存在。');
    }
    final c = _db.select('SELECT * FROM chapters WHERE work=? AND id=?', [
      work,
      id,
    ]).firstOrNull;
    if (c == null) throw const LibraryFailure('chapter_missing', '章节不存在。');
    final head = c['head'] as String;
    final original = body(work, id, head);
    final next = revision + 1;
    final restore = command.operation == 'restoreVersion';
    final text = restore
        ? original
        : approvedBody ?? command.payload['body'] as String;
    if (!restore && (text.trim().isEmpty || text.length > 100000)) {
      throw const LibraryFailure(
        'invalid_body',
        '正文不能为空，且不得超过 100000 个 UTF-16 单元。',
      );
    }
    if (restore || text != original) {
      final target = restore
          ? command.payload['versionId'] as String
          : 'version-$next';
      final version = TextVersion(id: target, body: text);
      if (restore) {
        if (_db.select(
          'SELECT 1 FROM versions WHERE work=? AND chapter=? AND id=?',
          [work, id, target],
        ).isEmpty) {
          throw const LibraryFailure('version_missing', '所选历史版本不存在。');
        }
        body(work, id, target);
      } else {
        final seq =
            _db.select(
                  'SELECT max(seq) AS n FROM versions WHERE work=? AND chapter=?',
                  [work, id],
                ).single['n']
                as int;
        _insertVersion(work, id, version, seq + 1, head);
      }
      _captureImpact(work, c['number'], id, head, target, next);
      _db.execute('UPDATE chapters SET head=?,review=0 WHERE work=? AND id=?', [
        target,
        work,
        id,
      ]);
      _db.execute(
        'UPDATE chapters SET review=1 WHERE work=? AND number>? AND review=0',
        [work, c['number']],
      );
      _changed(
        work,
        id,
        c['number'],
        target,
        next,
        command.operation,
        command.requestId,
      );
      if (restore) {
        _restorePrefix(work);
        _restoredImpact(work);
      }
      _retainReviews(work);
    }
  }

  void saveChanges(
    LibraryWorkspace base,
    LibraryWorkspace next, [
    LibraryCommand? command,
  ]) => _transaction(() {
    if (next.revision != base.revision + 1) {
      throw const FormatException('提交必须只递增一次修订号');
    }
    _advance(base.revision);
    _append(base, next, command: command);
  });

  void _append(
    LibraryWorkspace base,
    LibraryWorkspace next, {
    LibraryCommand? command,
    bool importing = false,
  }) {
    for (final work in next.works) {
      final id = work.id;
      final old = base.works.where((w) => w.id == id).firstOrNull;
      if (identical(old, work)) continue;
      String links(NovelWork w) =>
          jsonEncode(w.knowledgeLinks.map((l) => l.toJson()).toList());
      if (old == null) {
        _db.execute('INSERT INTO works VALUES(?,?,?,NULL)', [
          id,
          work.title,
          links(work),
        ]);
      } else if (old.title != work.title || links(work) != links(old)) {
        _db.execute('UPDATE works SET title=?,links=? WHERE id=?', [
          work.title,
          links(work),
          id,
        ]);
      }
      for (final (i, c) in work.chapters.indexed) {
        final before = i < (old?.chapters.length ?? 0)
            ? old!.chapters[i]
            : null;
        if (before == null) {
          _db.execute('INSERT INTO chapters VALUES(?,?,?,?,?,?)', [
            id,
            c.id,
            c.number,
            c.title,
            c.head,
            c.needsReview ? 1 : 0,
          ]);
        } else if (before.head != c.head ||
            before.needsReview != c.needsReview) {
          if (before.head != c.head && !importing) {
            _captureImpact(
              id,
              c.number,
              c.id,
              before.head,
              c.head,
              next.revision,
              after: c.body,
            );
          }
          _db.execute(
            'UPDATE chapters SET head=?,review=? WHERE work=? AND id=?',
            [c.head, c.needsReview ? 1 : 0, id, c.id],
          );
        }
        for (var n = before?.versions.length ?? 0; n < c.versions.length; n++) {
          // Format 2 did not record which version was active at each save.
          _insertVersion(id, c.id, c.versions[n], n + 1, before?.head);
        }
        if (before?.head != c.head) {
          _changed(
            id,
            c.id,
            c.number,
            c.head,
            next.revision,
            command?.operation ?? 'import',
            command?.requestId,
          );
        }
      }
      if (!importing) _retainReviews(id);
      for (final m in work.memories.skip(old?.memories.length ?? 0)) {
        _db.execute('INSERT INTO memories VALUES(?,?,?,?)', [
          id,
          m.id,
          jsonEncode(m.toJson()),
          importing ? 1 : 0,
        ]);
        if (!importing) {
          _db.execute('UPDATE works SET memory=? WHERE id=?', [m.id, id]);
          _db.execute(
            "UPDATE tasks SET status='completed' WHERE work=? AND status='pending'",
            [id],
          );
        }
      }
      for (final item in work.proposals) {
        final p = item.proposal;
        final before = old?.proposals
            .where((q) => q.proposal.id == p.id)
            .firstOrNull;
        if (before == null) {
          final summary = {
            ...p.toJson(),
            'baseHeads': {
              if (p.baseHeads.containsKey(p.chapterId))
                p.chapterId: p.baseHeads[p.chapterId],
            },
            'context': {},
            'usage': {},
          }..remove('body');
          _db.execute(
            authorLab
                ? "INSERT INTO proposals VALUES(?,?,?,?,?,?,'ordinary',NULL)"
                : 'INSERT INTO proposals VALUES(?,?,?,?,?,?)',
            [
              id,
              p.id,
              p.status,
              jsonEncode(summary),
              _put(jsonEncode(_pack(item.toJson()))),
              _put(p.body),
            ],
          );
          _recordDraft(id, command, p);
        } else if (before.proposal.status != p.status) {
          if (authorLab && _dynamic(id, p.id)) throw _invalidDraft;
          _db.execute('UPDATE proposals SET status=? WHERE work=? AND id=?', [
            p.status,
            id,
            p.id,
          ]);
        }
      }
      for (final (i, d) in work.discussions.indexed) {
        final prior = i < (old?.discussions.length ?? 0)
            ? old!.discussions[i]
            : null;
        if (identical(d, prior)) continue;
        if (d.turns.isNotEmpty &&
            d.turns.last.assistantMessageId != null &&
            d.turns.last.assistantMessageId !=
                prior?.turns.lastOrNull?.assistantMessageId) {
          _product(
            id,
            'discussion',
            jsonEncode([d.id, d.turns.last.assistantMessageId]),
            ModelRole.discussion,
          );
        }
        _db.execute('UPDATE state SET resources=revision');
        _db.execute(
          'INSERT INTO discussions VALUES(?,?,?,?) ON CONFLICT(work,id) DO UPDATE SET data=excluded.data,pending=excluded.pending',
          [
            id,
            d.id,
            jsonEncode(d.toJson()),
            d.turns.any((t) => t.status == 'pending') ? 1 : 0,
          ],
        );
      }
    }
    for (final library in next.libraries) {
      final id = library.id;
      final before = base.libraries.where((l) => l.id == id).firstOrNull;
      if (identical(library, before)) continue;
      _db.execute('UPDATE state SET resources=revision');
      if (before == null) {
        _db.execute('INSERT INTO libraries VALUES(?,?)', [id, library.name]);
      } else if (library.name != before.name) {
        _db.execute('UPDATE libraries SET name=? WHERE id=?', [
          library.name,
          id,
        ]);
      }
      for (final (i, d) in library.documents.indexed) {
        final old = i < (before?.documents.length ?? 0)
            ? before!.documents[i]
            : null;
        if (identical(old, d)) continue;
        _db.execute(
          'INSERT INTO documents VALUES(?,?,?) ON CONFLICT(library,id) DO UPDATE SET head=excluded.head',
          [id, d.id, d.head],
        );
        for (final v in d.versions.skip(old?.versions.length ?? 0)) {
          _db.execute('INSERT INTO knowledge VALUES(?,?,?,?)', [
            id,
            d.id,
            v.id,
            jsonEncode(v.toJson()),
          ]);
        }
      }
    }
    for (final r in next.receipts.entries) {
      if (!base.receipts.containsKey(r.key)) _receipt(r.key, r.value);
    }
  }
}
