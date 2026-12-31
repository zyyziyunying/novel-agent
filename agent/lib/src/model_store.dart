part of 'sqlite_library.dart';

// Keep the active path: old binaries check user_version before installing any
// tables. Moving the store would let them accidentally initialize a blank v3.
const _modelSchema = '''
CREATE TABLE model_config(singleton INTEGER PRIMARY KEY CHECK(singleton=1),revision INTEGER NOT NULL,active TEXT NOT NULL);
INSERT INTO model_config VALUES(1,0,'builtin-v0.3.0');
CREATE TABLE model_versions(id TEXT PRIMARY KEY,data TEXT NOT NULL);
CREATE TABLE model_overrides(work TEXT PRIMARY KEY REFERENCES works(id),data TEXT NOT NULL);
CREATE TABLE model_edits(id TEXT PRIMARY KEY,revision INTEGER UNIQUE,changed INTEGER,request TEXT NOT NULL,version TEXT NOT NULL);
CREATE TABLE model_bindings(id TEXT PRIMARY KEY,work TEXT,kind TEXT,signature TEXT,request TEXT REFERENCES objects(hash),preview TEXT REFERENCES objects(hash),provider TEXT,template TEXT,created INTEGER,previous TEXT REFERENCES model_bindings(id),result TEXT REFERENCES objects(hash));
CREATE TABLE model_attempts(binding TEXT REFERENCES model_bindings(id),seq INTEGER,step TEXT,role TEXT,target TEXT,attempt INTEGER,started INTEGER,status TEXT,units INTEGER,input TEXT REFERENCES objects(hash),wire TEXT REFERENCES objects(hash),usage TEXT,selection TEXT REFERENCES objects(hash),reason TEXT,PRIMARY KEY(binding,seq));
CREATE INDEX attempts_by_target ON model_attempts(binding,role,target,seq);
CREATE TABLE model_products(work TEXT,kind TEXT,product TEXT,binding TEXT REFERENCES model_bindings(id),seq INTEGER,origin TEXT,PRIMARY KEY(work,kind,product));
CREATE INDEX products_by_binding ON model_products(binding);
CREATE TABLE summary_variants(work TEXT,source TEXT,id TEXT,parameters TEXT,content TEXT REFERENCES objects(hash),PRIMARY KEY(work,source,id));
CREATE TABLE summary_picks(work TEXT,source TEXT,id TEXT,PRIMARY KEY(work,source));
CREATE TABLE blurb_picks(work TEXT PRIMARY KEY,id TEXT);
PRAGMA user_version=4;
''';

extension ModelStore on SqliteLibrary {
  void _integrity(Database db) {
    if (db.select('PRAGMA integrity_check').single.values.first != 'ok' ||
        db.select('PRAGMA foreign_key_check').isNotEmpty) {
      throw const FormatException('数据库完整性检查失败，停止升级');
    }
  }

  // The directory lock excludes other application writers. Checkpoint before
  // reserving the writer, then verify that the WAL is still empty. Preserve
  // original rowids (including implicit rowids used for history ordering).
  Directory _backupV3(Directory root) {
    final checkpoint = _db.select('PRAGMA wal_checkpoint(TRUNCATE)').single;
    if (checkpoint.values.first != 0) {
      throw const FormatException('旧库仍在使用，请停服后重试');
    }
    return _transaction(() {
      final source = File('${root.path}/${SqliteLibrary.fileName}');
      final wal = File('${source.path}-wal');
      if (wal.existsSync() && wal.lengthSync() != 0) {
        throw const FormatException('旧库仍有未合并的 WAL');
      }
      _integrity(_db);
      final stage = root.createTempSync('.backup-v3-');
      final copy = source.copySync('${stage.path}/library.sqlite');
      final file = copy.openSync(mode: FileMode.append);
      try {
        file.flushSync();
      } finally {
        file.closeSync();
      }
      final check = sqlite3.open(
        copy.absolute.uri.replace(query: 'immutable=1').toString(),
        uri: true,
        mode: OpenMode.readOnly,
      );
      try {
        _integrity(check);
        if (check.userVersion != 3 ||
            check.select('SELECT revision FROM state').single['revision'] !=
                revision ||
            source.lengthSync() != copy.lengthSync()) {
          throw const FormatException('格式 3 备份核验失败');
        }
      } finally {
        check.dispose();
      }
      final original = Directory('${root.path}/store-v3');
      final json = File('${original.path}/format2.backup');
      if (json.existsSync()) json.copySync('${stage.path}/format2.backup');
      return stage.renameSync(
        '${root.path}/backup-v3-${stage.path.split(Platform.pathSeparator).last.replaceFirst('.backup-v3-', '')}',
      );
    });
  }

  void _installModels(bool upgrading) {
    if (upgrading) _db.execute(_modelSchema);
    if (_db.userVersion !=
            (_checkpoints
                ? 7
                : authorLab
                ? 6
                : 4) ||
        _db
                .select('SELECT revision FROM model_config WHERE singleton=1')
                .length !=
            1) {
      throw const FormatException('模型配置存储异常');
    }
    _db.execute(
      "UPDATE model_attempts SET status='interrupted',reason='service_interrupted' WHERE status='running'",
    );
  }

  void _requireWork(String? work) {
    if (work != null &&
        _db.select('SELECT 1 FROM works WHERE id=?', [work]).isEmpty) {
      throw const LibraryFailure('target_missing', '作品不存在');
    }
  }

  ModelSettings modelSettings(NovelModel? model) {
    final row = _db.select('SELECT * FROM model_config').single;
    final deep = model is DeepSeekNovelModel ? model : null;
    final initial = deepSeekSettings(
      serviceModel: deep?.modelName ?? serviceAlias,
      mode: model == null
          ? 'offline'
          : deep == null
          ? 'fixture'
          : 'configured',
    );
    return initial.restore(
      revision: row['revision'],
      activeId: row['active'],
      history: _db
          .select('SELECT data FROM model_versions ORDER BY rowid')
          .map((v) => ProfileVersion.fromJson(_json(v['data']))),
      overrides: {
        for (final v in _db.select('SELECT * FROM model_overrides'))
          v['work'] as String: ModelOverrides.fromJson(_json(v['data'])),
      },
      defaults: deep?.initialOverrides,
    );
  }

  SettingsCatalog readSettings(SettingsQuery query, NovelModel? model) {
    _requireWork(query.data['work']);
    return modelSettings(model).read(query);
  }

  SettingsPreview previewSettings(
    SettingsPreviewRequest request,
    NovelModel? model,
  ) {
    _requireWork(request.work);
    return modelSettings(model).preview(request);
  }

  SettingsCatalog changeSettings(SettingsChange change, NovelModel? model) =>
      _transaction(() {
        final j = change.data;
        final work = j['work'] as String?;
        _requireWork(work);
        final canonical = jsonEncode(sortedJson(j));
        final current = modelSettings(model);
        final prior = _db.select(
          'SELECT request,version FROM model_edits WHERE id=?',
          [j['requestId']],
        ).firstOrNull;
        if (prior != null) {
          if (prior['request'] != canonical) throw _identityConflict;
          return current.read(
            SettingsQuery.fromJson({
              'work': ?work,
              'version': prior['version'],
            }),
          );
        }
        final now = DateTime.now().millisecondsSinceEpoch;
        final version = 'settings-${current.revision + 1}';
        final next = current.apply(change, versionId: version, createdAt: now);
        if (change.action == 'save') {
          _db.execute('INSERT INTO model_versions VALUES(?,?)', [
            version,
            jsonEncode(next.versions[version]),
          ]);
        } else if (work != null) {
          if (next.works.containsKey(work)) {
            _db.execute('INSERT OR REPLACE INTO model_overrides VALUES(?,?)', [
              work,
              jsonEncode(next.works[work]),
            ]);
          } else {
            _db.execute('DELETE FROM model_overrides WHERE work=?', [work]);
          }
        }
        final selected = change.action == 'save' ? version : next.active.id;
        _db.execute('UPDATE model_config SET revision=?,active=?', [
          next.revision,
          next.active.id,
        ]);
        _db.execute('INSERT INTO model_edits VALUES(?,?,?,?,?)', [
          j['requestId'],
          next.revision,
          now,
          canonical,
          selected,
        ]);
        return next.read(
          SettingsQuery.fromJson({'work': ?work, 'version': selected}),
        );
      });
}
