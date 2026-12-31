part of 'sqlite_library.dart';

// Formats 6 and 7 are only constructed in newly allocated synthetic directories.
const _authorSchema = '''
CREATE TABLE lab(id TEXT PRIMARY KEY, enabled INTEGER NOT NULL, epoch INTEGER NOT NULL);
CREATE TABLE goals(work TEXT REFERENCES works(id),id TEXT,control INTEGER,target INTEGER,permission INTEGER,round INTEGER,state TEXT,selection TEXT,goal TEXT,PRIMARY KEY(work,id));
CREATE TABLE sessions(work TEXT,goal TEXT,id TEXT,control INTEGER,state TEXT,ticket TEXT,context TEXT NOT NULL,dialog TEXT NOT NULL,log TEXT,PRIMARY KEY(work,goal,id),FOREIGN KEY(work,goal) REFERENCES goals(work,id));
CREATE TABLE manuscripts(work TEXT,goal TEXT,session TEXT,id TEXT,proof TEXT NOT NULL REFERENCES objects(hash),
 PRIMARY KEY(work,id),UNIQUE(work,goal,id),FOREIGN KEY(work,goal,session) REFERENCES sessions(work,goal,id));
CREATE TABLE registration(work TEXT,id TEXT,goal TEXT,round INTEGER,draft TEXT,proof TEXT NOT NULL,root TEXT NOT NULL,request TEXT UNIQUE REFERENCES receipts(id),rev INTEGER,
 PRIMARY KEY(work,id),UNIQUE(work,goal,round),UNIQUE(work,draft),FOREIGN KEY(work,goal,draft) REFERENCES manuscripts(work,goal,id));
CREATE TABLE author_results(request TEXT PRIMARY KEY REFERENCES receipts(id),data TEXT NOT NULL);
CREATE TABLE control_results(request TEXT PRIMARY KEY,fp TEXT NOT NULL,data TEXT NOT NULL);
ALTER TABLE versions ADD COLUMN units INTEGER NOT NULL;
CREATE TRIGGER reserve_control BEFORE INSERT ON receipts WHEN EXISTS(SELECT 1 FROM control_results WHERE request=NEW.id)
 BEGIN SELECT RAISE(ABORT,'reserved'); END;
ALTER TABLE proposals ADD COLUMN kind TEXT NOT NULL CHECK(kind IN ('ordinary','dynamic'));
ALTER TABLE proposals ADD COLUMN origin TEXT CHECK((kind='ordinary' AND origin IS NULL) OR (kind='dynamic' AND origin IS NOT NULL AND origin=id));
CREATE TRIGGER require_registration BEFORE INSERT ON proposals WHEN NEW.kind='dynamic'
 AND NOT EXISTS(SELECT 1 FROM registration WHERE work=NEW.work AND id=NEW.id AND root=NEW.root)
 BEGIN SELECT RAISE(ABORT,'origin'); END;
CREATE TRIGGER immutable_origin BEFORE UPDATE OF kind,origin,root,candidate,work,id ON proposals
 BEGIN SELECT RAISE(ABORT,'immutable'); END;
CREATE TRIGGER immutable_draft BEFORE UPDATE ON manuscripts BEGIN SELECT RAISE(ABORT,'immutable'); END;
CREATE TRIGGER immutable_registration BEFORE UPDATE ON registration BEGIN SELECT RAISE(ABORT,'immutable'); END;
PRAGMA user_version=6;
''';

final class AuthorSite {
  AuthorSite._(this.token, this.identity, this.schema);
  final String token, identity, schema;
  String get ticket =>
      base64Url.encode(utf8.encode(jsonEncode([token, identity, schema])));
  factory AuthorSite.fromTicket(String ticket) {
    final parts = items(
      jsonDecode(utf8.decode(base64Url.decode(ticket))),
      readText,
    );
    if (parts.length != 3 ||
        !RegExp(r'^h4-book-[a-zA-Z0-9_]+$').hasMatch(parts.first)) {
      throw const FormatException('合成票据无效');
    }
    return AuthorSite._(parts.first, parts[1], parts.last);
  }
  static final _held = <String>{};
  static Directory get _base {
    final dir = Directory(
      '${Directory.current.resolveSymbolicLinksSync()}/.local',
    )..createSync();
    _real(dir);
    return dir;
  }

  static void _real(FileSystemEntity file) {
    if (file.resolveSymbolicLinksSync() != file.path) {
      throw const FormatException('拒绝目录或文件别名');
    }
  }

  Directory get _dir => Directory('${_base.path}/$token');
  static String _identity(File file) {
    _real(file);
    final stat = Process.runSync('/usr/bin/stat', [
      if (Platform.isMacOS) ...['-f', '%d:%i:%l'] else ...['-c', '%d:%i:%h'],
      file.path,
    ]);
    final value = stat.stdout.toString().trim();
    if (stat.exitCode != 0 || !RegExp(r'^\d+:\d+:1$').hasMatch(value)) {
      throw const FormatException('合成文件身份异常');
    }
    return value;
  }

  static String _layout(Database db) {
    final rows = db.select(
      "SELECT type,name,sql FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY type,name",
    );
    final checkpoints = rows.any((r) => r['name'] == 'checkpoint_links');
    if (checkpoints != (db.userVersion == 7)) {
      throw const FormatException('检查点结构与合成库格式不符');
    }
    return digest([for (final r in rows) r.values.toList()]);
  }

  static String _paths(Directory root) {
    _real(root);
    final active = Directory('${root.path}/store-v3');
    _real(active);
    final path = '${active.path}/library.sqlite';
    for (final suffix in ['-wal', '-shm', '-journal']) {
      if (FileSystemEntity.typeSync('$path$suffix', followLinks: false) !=
          FileSystemEntityType.notFound) {
        _identity(File('$path$suffix'));
      }
    }
    return digest([
      _identity(File(path)),
      _identity(File('${root.path}/agent.lock')),
    ]);
  }

  static AuthorSite create({
    void Function(String)? checkpoint,
    bool checkpoints = false,
  }) => _publish(null, checkpoint, checkpoints: checkpoints);
  static AuthorSite _publish(
    File? copy,
    void Function(String)? checkpoint, {
    bool checkpoints = false,
  }) {
    final dir = _base.createTempSync('h4-book-');
    final id = dir.uri.pathSegments.where((s) => s.isNotEmpty).last;
    File('${dir.path}/agent.lock').createSync(exclusive: true);
    final stage = dir.createTempSync('.new-');
    final file = '${stage.path}/library.sqlite';
    if (copy != null) copy.copySync(file);
    final store = SqliteLibrary._(sqlite3.open(file));
    late final String schema;
    try {
      final db = store._db;
      db.execute('PRAGMA foreign_keys=ON; PRAGMA synchronous=FULL;');
      if (copy == null) {
        store._transaction(() {
          db.execute(_schema);
          db.execute(_modelSchema);
          db.execute(_storySchema);
          db.execute(_taskSchema);
          store._installImpact();
          store._upgradeInventory();
          store._installWorkflows();
          db.execute(_authorSchema);
          if (checkpoints) db.execute(_checkpointSchema);
          db.execute("INSERT INTO state VALUES(0,0,NULL,0)");
          db.execute('INSERT INTO lab VALUES(?,1,0)', [id]);
        });
      }
      store._integrity(db);
      schema = _layout(db);
      if (!{6, 7}.contains(db.userVersion)) {
        throw const FormatException('非合成格式');
      }
    } finally {
      store.close();
    }
    checkpoint?.call('beforePublish');
    stage.renameSync('${dir.path}/store-v3');
    checkpoint?.call('published');
    return AuthorSite._(id, _paths(dir), schema);
  }

  RandomAccessFile _lock() {
    if (_held.contains(token)) throw const FormatException('合成库正在使用');
    if (_paths(_dir) != identity) throw const FormatException('合成库身份已变化');
    final lock = File(
      '${_dir.path}/agent.lock',
    ).openSync(mode: FileMode.append);
    try {
      lock.lockSync(FileLock.exclusive);
      if (_paths(_dir) != identity) throw const FormatException('锁定后身份变化');
      return lock;
    } catch (_) {
      lock.closeSync();
      rethrow;
    }
  }

  SqliteLibrary open({
    void Function(Database)? onOpen,
    Decide? fixture,
    void Function(String)? boundary,
  }) {
    final lock = _lock();
    Database? db;
    try {
      db = sqlite3.open(
        '${_dir.path}/${SqliteLibrary.fileName}',
        mode: OpenMode.readWrite,
      );
      if (!{6, 7}.contains(db.userVersion) || _layout(db) != schema) {
        throw const FormatException('格式或结构异常');
      }
      final store = SqliteLibrary._(db)
        .._fixture = fixture ?? authorFixture
        .._authorLock = lock
        .._siteId = token
        .._boundary = boundary
        .._checkpoints = db.userVersion == 7;
      store._integrity(db);
      if (db.select('PRAGMA journal_mode=WAL').single.values.first != 'wal') {
        throw const FormatException('无法启用 WAL');
      }
      db.execute('PRAGMA synchronous=FULL; PRAGMA foreign_keys=ON;');
      store._installStory(null, null);
      if (store._checkpoints) {
        store._auditRestart();
      } else {
        db.execute(
          "UPDATE sessions SET state='interrupted' WHERE state='running'",
        );
        // Interruptions never authorize re-dispatch. Reconcile usage only.
        for (final row in db.select(
          "SELECT rowid,ticket,dialog,context FROM sessions WHERE log IS NULL AND ticket IS NOT NULL",
        )) {
          try {
            final ledger = RunLedger.reopen(
              RunFile.fromTicket(row['ticket']),
              () => 0,
            );
            try {
              final c = _json(row['context']);
              final scope = ledger.scope;
              if (scope['root'] != c['session'] ||
                  scope['work'] != c['basis']['work'] ||
                  scope['workspace'] != c['basis']['library'] ||
                  scope['goal'] != digest(c['instruction'])) {
                throw const FormatException('账本归属不符');
              }
              final log = _usageLog(ledger)
                ..['dialog'] = jsonDecode(row['dialog']);
              db.execute('UPDATE sessions SET log=? WHERE rowid=?', [
                jsonEncode(log),
                row['rowid'],
              ]);
            } finally {
              ledger.close();
            }
          } on Object {
            // Leave the full ceiling held when no verifiable ledger exists.
          }
        }
      }
      onOpen?.call(db);
      _held.add(token);
      return store;
    } catch (_) {
      db?.dispose();
      lock.closeSync();
      rethrow;
    }
  }
}

// Only a successfully published snapshot can construct this handle. Restoration
// always gets new file identities. Archived ledgers are evidence, not workers.
final class AuthorBackup {
  AuthorBackup._(this._directory, this._manifest);
  final Directory _directory;
  final Map<String, String> _manifest;
  static String _hash(File file) =>
      sha256.convert(file.readAsBytesSync()).toString();
  static int _check(File file, int format) {
    AuthorSite._identity(file);
    final db = sqlite3.open(
      file.uri.replace(query: 'immutable=1').toString(),
      uri: true,
      mode: OpenMode.readOnly,
    );
    try {
      if (db.userVersion != format && !(format == 6 && db.userVersion == 7)) {
        throw const FormatException('备份格式不符');
      }
      SqliteLibrary._(db)._integrity(db);
      return db.userVersion;
    } finally {
      db.dispose();
    }
  }

  String get ticket => base64Url.encode(
    utf8.encode(
      jsonEncode([
        _directory.uri.pathSegments.where((s) => s.isNotEmpty).last,
        digest(_manifest),
      ]),
    ),
  );
  factory AuthorBackup.fromTicket(String ticket) {
    final parts = items(
      jsonDecode(utf8.decode(base64Url.decode(ticket))),
      readText,
    );
    if (parts.length != 2 ||
        !RegExp(r'^h4-backup-[a-zA-Z0-9_]+$').hasMatch(parts.first)) {
      throw const FormatException('无效备份票据');
    }
    final dir = Directory('${AuthorSite._base.path}/${parts.first}');
    AuthorSite._real(dir);
    final file = File('${dir.path}/manifest.json');
    AuthorSite._identity(file);
    final manifest = _json(file.readAsStringSync()).cast<String, String>();
    if (digest(manifest) != parts.last ||
        !manifest.containsKey('library.sqlite') ||
        manifest.keys.any(
          (k) =>
              !RegExp(r'^(library|h2-run-[a-zA-Z0-9_]+)\.sqlite$').hasMatch(k),
        )) {
      throw const FormatException('备份清单不符');
    }
    return AuthorBackup._(dir, manifest);
  }
  AuthorSite restore() {
    AuthorBackup.fromTicket(ticket);
    AuthorSite._real(_directory);
    final format = _check(File('${_directory.path}/library.sqlite'), 6);
    for (final e in _manifest.entries) {
      final f = File('${_directory.path}/${e.key}');
      if (e.key != 'library.sqlite') _check(f, format == 7 ? 202 : 201);
      if (_hash(f) != e.value) throw const FormatException('备份内容已变化');
    }
    final fresh = AuthorSite._publish(
      File('${_directory.path}/library.sqlite'),
      null,
    );
    // Never point a recovered service at another live tree's ledger.
    final target = fresh._dir;
    final db = sqlite3.open(
      '${target.path}/${SqliteLibrary.fileName}',
      mode: OpenMode.readWrite,
    );
    try {
      SqliteLibrary._(db)._transaction(() {
        for (final row in db.select(
          'SELECT rowid,ticket FROM sessions WHERE ticket IS NOT NULL',
        )) {
          final old = RunFile.fromTicket(row['ticket']);
          if (!_manifest.containsKey('${old.token}.sqlite')) {
            throw const FormatException('缺少运行记录');
          }
          final next = RunFile.create();
          File(
            '${_directory.path}/${old.token}.sqlite',
          ).copySync('${AuthorSite._base.path}/${next.token}/events.sqlite');
          if (format == 7) {
            _Journal.open(next).close();
          } else {
            RunLedger.reopen(next, () => 0).close();
          }
          db.execute('UPDATE sessions SET ticket=? WHERE rowid=?', [
            next.ticket,
            row['rowid'],
          ]);
        }
      });
    } finally {
      db.dispose();
    }
    return fresh;
  }
}

extension AuthorRecovery on AuthorSite {
  AuthorBackup backup({void Function(String)? checkpoint}) {
    final lock = _lock();
    final sources = <String, Database>{};
    final hashes = <String, String>{};
    try {
      final stage = AuthorSite._base.createTempSync('.h4-copy-');
      Database freeze(String name, File file, int format) {
        AuthorSite._identity(file);
        final db = sqlite3.open(file.path, mode: OpenMode.readWrite);
        sources[name] = db;
        if ((db.userVersion != format &&
                !(format == 6 && db.userVersion == 7)) ||
            db.select('PRAGMA wal_checkpoint(TRUNCATE)').single.values.first !=
                0) {
          throw const FormatException('格式错误或 WAL 忙');
        }
        db.execute('BEGIN IMMEDIATE');
        final wal = File('${file.path}-wal');
        if (wal.existsSync() && wal.lengthSync() != 0) {
          throw const FormatException('日志尚未合并');
        }
        SqliteLibrary._(db)._integrity(db);
        final target = file.copySync('${stage.path}/$name');
        final handle = target.openSync(mode: FileMode.append);
        try {
          handle.flushSync();
        } finally {
          handle.closeSync();
        }
        AuthorBackup._check(target, format);
        if (target.lengthSync() != file.lengthSync() ||
            AuthorBackup._hash(target) != AuthorBackup._hash(file)) {
          throw const FormatException('备份校验失败');
        }
        hashes[name] = AuthorBackup._hash(target);
        return db;
      }

      final db = freeze(
        'library.sqlite',
        File('${_dir.path}/${SqliteLibrary.fileName}'),
        6,
      );
      if (AuthorSite._layout(db) != schema) throw const FormatException('结构异常');
      for (final row in db.select(
        'SELECT ticket FROM sessions WHERE ticket IS NOT NULL',
      )) {
        final f = RunFile.fromTicket(row['ticket']);
        if (db.userVersion == 7) {
          final journal = _Journal.open(f);
          try {
            journal.load(
              SqliteLibrary._(db)._one(
                'SELECT l.* FROM checkpoint_links l JOIN sessions s ON s.work=l.work AND s.goal=l.goal AND s.id=l.session WHERE s.ticket=?',
                [f.ticket],
              ),
            );
          } finally {
            journal.close();
          }
        } else {
          RunLedger.reopen(f, () => 0).close();
        }
        freeze(
          '${f.token}.sqlite',
          File('${AuthorSite._base.path}/${f.token}/events.sqlite'),
          db.userVersion == 7 ? 202 : 201,
        );
      }
      File(
        '${stage.path}/manifest.json',
      ).writeAsStringSync(jsonEncode(hashes), flush: true);
      checkpoint?.call('copy');
      final published = stage.renameSync(
        '${AuthorSite._base.path}/h4-backup-${stage.path.split("-").last}',
      );
      return AuthorBackup._(published, hashes);
    } finally {
      for (final db in sources.values) {
        if (!db.autocommit) db.execute('ROLLBACK');
        db.dispose();
      }
      lock.closeSync();
    }
  }
}
