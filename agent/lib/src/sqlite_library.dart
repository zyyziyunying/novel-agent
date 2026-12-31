import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ffi' as ffi;

import 'package:http/http.dart' as http;
import 'package:crypto/crypto.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';

import 'library_repository.dart';
import 'library_service.dart';

import 'model.dart';
import 'model_settings.dart';
import 'knowledge_reader.dart';

import 'harness/harness.dart';
import 'harness/bounded_context.dart';
import 'openai_responses.dart' show OpenAiWriter;
import 'harness/run_record.dart';
import 'harness/author_fixture.dart';
import 'harness/ledger.dart';
import 'harness/materials.dart';
import 'harness/protocol.dart' show digest, Tool, Decision;
import 'harness/skills.dart';

part 'author_store.dart';
part 'author_changes.dart';
part 'author_run.dart';
part 'author_materials.dart';
part 'history_lookup.dart';
part 'checkpoint_journal.dart';
part 'checkpoint_session.dart';
part 'checkpoint_step.dart';
part 'sqlite_changes.dart';
part 'model_store.dart';
part 'model_bindings.dart';
part 'story_plans.dart';
part 'story_nodes.dart';
part 'summaries.dart';
part 'task_context.dart';
part 'impact.dart';
part 'impact_graph.dart';
part 'impact_replay.dart';
part 'workflow_store.dart';
part 'workflow_runner.dart';

String _digest(String value) => sha256.convert(utf8.encode(value)).toString();
Json _json(String encoded) => jsonDecode(encoded) as Json;

/// The caller holds agent.lock throughout migration, operation or rollback.
/// Only the atomically published directory is a committed store.
class SqliteLibrary implements LibraryRepository {
  SqliteLibrary._(this._db);
  final Database _db;
  String serviceAlias = 'deepseek-flash';
  final Map<String, Future<Json>> _derived = {};
  final _flowBusy = <(String, String)>{};
  (String, int?, int)? _scopeKey;
  Map<String, _Scope> _scopes = {};
  int _serial = 0;
  final _generating =
      <(String, String, String?, bool, String?), Future<Json>>{};
  static const fileName = 'store-v3/library.sqlite';
  static SqliteLibrary _connect(String file, {bool create = false}) {
    final db = sqlite3.open(
      file,
      mode: create ? OpenMode.readWriteCreate : OpenMode.readWrite,
    );
    try {
      if (!create && !{3, 4}.contains(db.userVersion)) {
        throw const FormatException('存储格式不支持');
      }
      if (db.select('PRAGMA journal_mode=WAL').single.values.first != 'wal') {
        throw const FormatException('无法启用 WAL');
      }
      db.execute('PRAGMA synchronous=FULL; PRAGMA foreign_keys=ON;');
      return SqliteLibrary._(db);
    } catch (_) {
      db.dispose();
      rethrow;
    }
  }

  static SqliteLibrary open(
    Directory root, {
    void Function(Directory)? beforeVerify,
    void Function(Database)? onOpen,
    void Function(Directory, Database)? beforeUpgradeCommit,
    String serviceModel = 'deepseek-flash',
  }) {
    root.createSync(recursive: true);
    final active = Directory('${root.path}/store-v3');
    if (!active.existsSync()) {
      if (File('${root.path}/library.sqlite').existsSync() ||
          root.listSync().any(
            (entry) =>
                entry is Directory &&
                entry.uri.pathSegments
                    .where((v) => v.isNotEmpty)
                    .last
                    .startsWith('backup-v3-'),
          )) {
        throw const FormatException('检测到独立库或格式 3 备份，请核对数据目录，拒绝初始化空库');
      }
      final source = File('${root.path}/library-workspace.json');
      final raw = source.existsSync() ? source.readAsBytesSync() : null;
      final original = raw == null
          ? emptyLibraryWorkspace()
          : LibraryWorkspace.fromJson(jsonDecode(utf8.decode(raw)));
      final stage = root.createTempSync('.import-');
      if (raw != null) {
        File('${stage.path}/format2.backup').writeAsBytesSync(raw, flush: true);
      }
      final file = '${stage.path}/library.sqlite';
      final store = _connect(file, create: true);
      try {
        store._transaction(() {
          store._db.execute(_schema);
          store._db.execute(_modelSchema);
          store._db.execute(_storySchema);
          store._db.execute('INSERT INTO state VALUES(?,?,?,0)', [
            original.revision,
            original.revision,
            raw == null ? null : sha256.convert(raw).toString(),
          ]);
          store._append(emptyLibraryWorkspace(), original, importing: true);
        });
      } finally {
        store.close();
      }
      beforeVerify?.call(stage);
      final check = _connect(file);
      try {
        if (check._db.select('PRAGMA integrity_check').single.values.first !=
                'ok' ||
            check._db.select('PRAGMA foreign_key_check').isNotEmpty ||
            jsonEncode(check._read().toJson()) !=
                jsonEncode(original.toJson())) {
          throw const FormatException('格式 2 导入核验失败');
        }
        if (raw != null) check._verifyBackup(stage, source);
      } finally {
        check.close();
      }
      stage.renameSync(active.path);
    }
    final result = _connect('${root.path}/$fileName');
    try {
      result.revision;
      result.serviceAlias = serviceModel;
      final backup = result._db.userVersion == 3
          ? result._backupV3(root)
          : null;
      result._installStory(backup, beforeUpgradeCommit);
      onOpen?.call(result._db);
      return result;
    } catch (_) {
      result.close();
      rethrow;
    }
  }

  void _verifyBackup(Directory active, File source) {
    final digest = _db.select('SELECT backup FROM state').single['backup'];
    final bytes = File('${active.path}/format2.backup').readAsBytesSync();
    if (sha256.convert(bytes).toString() != digest ||
        sha256.convert(source.readAsBytesSync()).toString() != digest) {
      throw const FormatException('原文件或备份已改变，拒绝切换');
    }
    LibraryWorkspace.fromJson(jsonDecode(utf8.decode(bytes)));
  }

  static void rollback(Directory root) {
    final active = Directory('${root.path}/store-v3');
    final db = _connect('${root.path}/$fileName');
    try {
      final state = db._db.select('SELECT * FROM state').single;
      if (state['backup'] == null ||
          state['revision'] != state['initial'] ||
          db._db.userVersion == 4 &&
              (db._db.select('SELECT 1 FROM model_edits LIMIT 1').isNotEmpty ||
                  db._db
                      .select('SELECT 1 FROM model_bindings LIMIT 1')
                      .isNotEmpty)) {
        throw const FormatException('没有备份或已有新写入，禁止回退');
      }
      db._verifyBackup(active, File('${root.path}/library-workspace.json'));
    } finally {
      db.close();
    }
    active.renameSync(
      '${root.path}/archive-${DateTime.now().microsecondsSinceEpoch}',
    );
  }

  final _turns = <String, _AuthorTurn>{};
  Decide _fixture = authorFixture;
  bool _closed = false;
  bool _checkpoints = false;
  final _owners = <String, int>{};
  final _stepping = <String, _Branch>{};
  String? _boot;
  void Function(String)? _boundary;
  String? _siteId;
  RandomAccessFile? _authorLock;
  bool get authorLab => _authorLock != null;
  void close() {
    _closed = true;
    for (final t in _turns.values.where((t) => !t.running)) {
      t.ledger.close();
    }
    _turns.clear();
    _db.dispose();
    _authorLock?.closeSync();
    if (_siteId != null) AuthorSite._held.remove(_siteId);
  }

  int get revision =>
      _db.select('SELECT revision FROM state').single['revision'] as int;
  T _transaction<T>(T Function() write) {
    _db.execute('BEGIN IMMEDIATE');
    try {
      final result = write();
      _db.execute('COMMIT');
      return result;
    } catch (_) {
      if (!_db.autocommit) _db.execute('ROLLBACK');
      rethrow;
    }
  }

  String _put(String value) {
    final key = _digest(value);
    _db.execute('INSERT OR IGNORE INTO objects VALUES(?,?)', [key, value]);
    if (_get(key, '写入') != value) {
      throw const FormatException('内容摘要冲突或文本无法无损保存');
    }
    return key;
  }

  String _get(String key, String source) {
    final value =
        _db.select('SELECT content FROM objects WHERE hash=?', [
              key,
            ]).firstOrNull?['content']
            as String?;
    if (value == null || _digest(value) != key) {
      throw FormatException('内容对象缺失或损坏：$source');
    }
    return value;
  }

  // Wrap every container, so even arbitrary legacy keys cannot impersonate a
  // reference. Repeated manifests and long arrays share ordered 32-item blocks.
  Object? _pack(Object? value, [String? field]) {
    if (value is String && (field == 'body' || value.length > 512)) {
      return ['text', _put(value)];
    }
    final bool map = value is Map;
    if (!map && value is! List) return value;
    final entries = map
        ? value.entries.map((e) => [e.key, _pack(e.value, e.key)]).toList()
        : (value as List).map((v) => _pack(v)).toList();
    final split =
        entries.length > 32 ||
        const {
          'baseHeads',
          'chapterHeads',
          'memory',
          'documents',
          'knowledgeDocuments',
          'knowledgeCatalog',
          'acceptedChapters',
          'discussionMessages',
        }.contains(field);
    return [
      map ? 'map' : 'list',
      split,
      if (!split)
        entries
      else
        [
          for (int i = 0; i < entries.length; i += 32)
            _put(jsonEncode(entries.skip(i).take(32).toList())),
        ],
    ];
  }

  Object? _unpack(Object? value, String source) {
    if (value is! List) return value;
    if (value.first == 'text') return _get(value[1], source);
    final items = value[1] == true
        ? [for (final key in value[2]) ...jsonDecode(_get(key, source)) as List]
        : value[2] as List;
    return value.first == 'map'
        ? <String, dynamic>{for (final e in items) e[0]: _unpack(e[1], source)}
        : [for (final v in items) _unpack(v, source)];
  }

  String body(String work, String chapter, String version) {
    final row = _db.select(
      'SELECT hash FROM versions WHERE work=? AND chapter=? AND id=?',
      [work, chapter, version],
    ).firstOrNull;
    final source = '$work / $chapter / $version';
    if (row == null) throw FormatException('版本不存在：$source');
    return _get(row['hash'], source);
  }

  WorkProposal proposal(String work, String id) {
    final row = _db.select(
      'SELECT root,status FROM proposals WHERE work=? AND id=?',
      [work, id],
    ).firstOrNull;
    if (row == null) throw const FormatException('提案不存在');
    final source = '$work / $id';
    final data = _unpack(jsonDecode(_get(row['root'], source)), source) as Json;
    data['proposal']['status'] = row['status'];
    final result = WorkProposal.fromJson(data);
    if (result.workId != work || result.proposal.id != id) {
      throw FormatException('提案来源错误：$source');
    }
    return result;
  }

  // A replay reports the original edit even after the author has moved on.
  Json change(LibraryCommand command, BoundReceipt receipt) {
    final work = command.target.workId;
    final event = work == null
        ? null
        : _db.select(
            'SELECT chapter,head FROM events WHERE work=? AND revision=? AND request=?',
            [work, receipt.revision, command.requestId],
          ).firstOrNull;
    return {
      'operation': command.operation,
      'target': command.target.toJson(),
      if (event != null) ...{
        'chapterId': event['chapter'],
        'versionId': event['head'],
      },
      if (command.payload['proposalId'] case final String id) 'proposalId': id,
      if (command.payload['documentId'] case final String id) ...{
        'documentId': id,
        'versionId': command.payload['version']['id'],
      },
    };
  }

  BoundReceipt? receipt(String id) {
    final row = _db.select('SELECT data FROM receipts WHERE id=?', [
      id,
    ]).firstOrNull;
    return row == null ? null : BoundReceipt.fromJson(_json(row['data']));
  }

  @override
  Future<LibraryWorkspace> load() async => _read();

  bool get hasInterrupted => _db
      .select('SELECT 1 FROM discussions WHERE pending=1 LIMIT 1')
      .isNotEmpty;

  LibraryWorkspace forCommand(
    LibraryCommand command, {
    bool verifyOnly = false,
  }) => _read(command: command, verifyOnly: verifyOnly);

  // A scoped view is never serialized as a format 2 response. Only new
  // versions and explicit changes relative to this same view may be written.
  LibraryWorkspace _read({LibraryCommand? command, bool verifyOnly = false}) {
    final full = command == null;
    final scoped =
        command?.operation == 'adoptDiscussionMessage' &&
            command!.target.kind == 'work' &&
            hasDiscussionInput(command) ||
        const {
          'proposeChapter',
          'proposeEdit',
          'sendDiscussionMessage',
          'acceptProposal',
        }.contains(command?.operation);
    final works = <NovelWork>[];
    for (final w in _db.select('SELECT * FROM works ORDER BY rowid')) {
      final id = w['id'] as String;
      final owner = id == command?.target.workId;
      final current =
          owner &&
          const {
            'proposeChapter',
            'proposeEdit',
            'acceptProposal',
            'sendDiscussionMessage',
            'adoptDiscussionMessage',
            'rebuildMemory',
          }.contains(command?.operation);
      String? targetChapter;
      if (scoped && owner) {
        targetChapter =
            command!.payload['chapterId'] ??
            command.payload['proposal']?['proposal']?['chapterId'];
        if (command.operation == 'acceptProposal') {
          targetChapter = _db.select(
            "SELECT json_extract(summary,'\$.chapterId') AS chapter FROM proposals WHERE work=? AND id=?",
            [id, command.payload['proposalId']],
          ).firstOrNull?['chapter'];
        }
      }
      final versions = <String, List<TextVersion>>{};
      for (final v in _db.select(
        'SELECT v.chapter,v.id,v.hash,c.head FROM versions v JOIN chapters c ON v.work=c.work AND v.chapter=c.id WHERE v.work=? ORDER BY c.number,v.seq',
        [id],
      )) {
        final chapter = v['chapter'] as String;
        final version = v['id'] as String;
        (versions[chapter] ??= []).add(
          TextVersion(
            id: version,
            body:
                full ||
                    current &&
                        (!scoped || !verifyOnly && chapter == targetChapter) &&
                        version == v['head']
                ? _get(v['hash'], '$id / $chapter / $version')
                : '',
          ),
        );
      }
      final chapters = [
        for (final c in _db.select(
          'SELECT * FROM chapters WHERE work=? ORDER BY number',
          [id],
        ))
          Chapter(
            id: c['id'],
            number: c['number'],
            title: c['title'],
            head: c['head'],
            needsReview: c['review'] == 1,
            versions: versions[c['id']] ?? [],
          ),
      ];
      final target =
          command?.payload['proposalId'] ??
          command?.payload['proposal']?['proposal']?['id'];
      works.add(
        NovelWork(
          id: id,
          title: w['title'],
          knowledgeLinks: items(jsonDecode(w['links']), LibraryLink.fromJson),
          chapters: chapters,
          proposals: [
            if (full)
              for (final p in _db.select(
                'SELECT id FROM proposals WHERE work=? ORDER BY rowid',
                [id],
              ))
                proposal(id, p['id'])
            else if (owner &&
                target is String &&
                _db.select('SELECT 1 FROM proposals WHERE work=? AND id=?', [
                  id,
                  target,
                ]).isNotEmpty)
              proposal(id, target),
          ],
          memories: [
            if (full) ...[
              for (final m in _db.select(
                'SELECT data FROM memories WHERE work=? ORDER BY rowid',
                [id],
              ))
                MemorySnapshot.fromJson(_json(m['data'])),
              for (final r in _db.select(
                'SELECT node FROM published_nodes WHERE work=? ORDER BY rowid',
                [id],
              ))
                _snapshot(id, r['node']),
            ] else if (current &&
                w['memory'] != null &&
                (!scoped || _active(id, chapters.length) == w['memory']))
              scoped
                  ? MemorySnapshot(
                      id: w['memory'],
                      sourceHeads: {for (final c in chapters) c.id: c.head},
                      facts: [],
                    )
                  : _snapshot(id, w['memory']),
          ],
          discussions: [
            for (final d in _db.select(
              'SELECT data FROM discussions WHERE work=? ORDER BY rowid',
              [id],
            ))
              Discussion.fromJson(_json(d['data'])),
          ],
        ),
      );
    }
    final libraries = _libraries(directoryOnly: scoped);
    return LibraryWorkspace(
      revision: revision,
      works: works,
      libraries: libraries,
      receipts: {
        if (full)
          for (final r in _db.select('SELECT * FROM receipts ORDER BY rowid'))
            r['id']: BoundReceipt.fromJson(_json(r['data']))
        else ...{
          command.requestId: ?receipt(command.requestId),
          for (final w in works)
            for (final d in w.discussions)
              for (final t in d.turns) t.requestId: receipt(t.requestId)!,
        },
      },
    );
  }

  List<KnowledgeLibrary> _libraries({bool directoryOnly = false}) => [
    for (final l in _db.select('SELECT * FROM libraries ORDER BY rowid'))
      KnowledgeLibrary(
        id: l['id'],
        name: l['name'],
        documents: [
          for (final d in _db.select(
            'SELECT * FROM documents WHERE library=? ORDER BY rowid',
            [l['id']],
          ))
            KnowledgeDocument(
              id: d['id'],
              head: d['head'],
              versions: [
                for (final v in _db.select(
                  "SELECT data FROM ${directoryOnly ? 'knowledge_directory' : 'knowledge'} WHERE library=? AND document=? ORDER BY rowid",
                  [l['id'], d['id']],
                ))
                  KnowledgeVersion.fromJson(_json(v['data'])),
              ],
            ),
        ],
      ),
  ];

  Json preview(String work, String id) {
    final row = _db.select(
      'SELECT candidate,summary FROM proposals WHERE work=? AND id=?',
      [work, id],
    ).firstOrNull;
    if (row == null) throw const FormatException('提案不存在');
    final summary = _json(row['summary']);
    final chapter = summary['chapterId'];
    final base = summary['baseHeads'][chapter];
    return {
      'work': work,
      'id': id,
      'before': base == null ? null : body(work, chapter, base),
      'after': _get(row['candidate'], '$work / $id'),
    };
  }

  int get resourceRevision =>
      _db.select('SELECT resources FROM state').single['resources'] as int;
  Json resources() {
    final discussions = <String, List<Json>>{};
    final receipts = <String, Json>{};
    for (final r in _db.select(
      'SELECT work,data FROM discussions ORDER BY rowid',
    )) {
      final d = _json(r['data']);
      (discussions[r['work']] ??= []).add(d);
      for (final turn in d['turns']) {
        final id = turn['requestId'];
        receipts[id] = receipt(id)!.toJson();
      }
    }
    return {
      'libraries': _libraries().map((l) => l.toJson()).toList(),
      'discussions': discussions,
      'receipts': receipts,
    };
  }

  Json index() {
    final works = <Json>[];
    for (final w in _db.select('SELECT * FROM works ORDER BY rowid')) {
      final id = w['id'];
      final versions = <String, List<String>>{};
      for (final v in _db.select(
        'SELECT chapter,id FROM versions WHERE work=? ORDER BY chapter,seq',
        [id],
      )) {
        (versions[v['chapter']] ??= []).add(v['id']);
      }
      works.add({
        'id': id,
        'title': w['title'],
        'knowledgeLinks': jsonDecode(w['links']),
        'chapters': [
          for (final c in _db.select(
            'SELECT * FROM chapters WHERE work=? ORDER BY number',
            [id],
          ))
            {
              'id': c['id'],
              'title': c['title'],
              'head': c['head'],
              'number': c['number'],
              'needsReview': c['review'] == 1,
              'versions': versions[c['id']],
            },
        ],
        'proposals': [
          for (final p in _db.select(
            'SELECT summary,status FROM proposals WHERE work=? ORDER BY rowid',
            [id],
          ))
            {..._json(p['summary']), 'status': p['status']},
        ],
        'memoryId': w['memory'],
        'covered': covered(id),
        'blockers': nextBlockers(id),
        'itemReviews': itemReviews(id),
      });
    }
    return {
      'works': works,
      'resourcesRevision': resourceRevision,
      'empty': [
        for (final row in _db.select(
          'SELECT c.work,c.id FROM chapters c JOIN versions v ON c.work=v.work AND c.id=v.chapter AND c.head=v.id WHERE v.blank=1',
        ))
          [row['work'], row['id']],
      ],
    };
  }

  Json memory(String work, String id) {
    if (_db.select('SELECT 1 FROM published_nodes WHERE work=? AND node=?', [
      work,
      id,
    ]).isNotEmpty) {
      return _snapshot(work, id).toJson();
    }
    final row = _db.select('SELECT data FROM memories WHERE work=? AND id=?', [
      work,
      id,
    ]).firstOrNull;
    if (row == null) throw const FormatException('记忆来源缺失');
    return _json(row['data']);
  }

  @override
  Future<void> save(LibraryWorkspace workspace, int expectedRevision) async {
    final base = _read();
    if (base.revision != expectedRevision) {
      throw const LibraryRepositoryConflict();
    }
    saveChanges(base, workspace);
  }
}

const _schema = '''
PRAGMA user_version=3;
CREATE TABLE state(revision INTEGER,initial INTEGER,backup TEXT,resources INTEGER);
CREATE TABLE objects(hash TEXT PRIMARY KEY,content TEXT NOT NULL);
CREATE TABLE works(id TEXT PRIMARY KEY,title TEXT,links TEXT,memory TEXT);
CREATE TABLE chapters(work TEXT,id TEXT,number INTEGER,title TEXT,head TEXT,review INTEGER,PRIMARY KEY(work,id),UNIQUE(work,number));
CREATE TABLE versions(work TEXT,chapter TEXT,id TEXT,seq INTEGER,parent TEXT,hash TEXT REFERENCES objects(hash),blank INTEGER,PRIMARY KEY(work,chapter,id),UNIQUE(work,chapter,seq));
CREATE TABLE events(work TEXT,revision INTEGER,previous INTEGER,chapter TEXT,head TEXT,operation TEXT,request TEXT,PRIMARY KEY(work,revision,chapter));
CREATE TABLE tasks(work TEXT,revision INTEGER,firstChapter INTEGER,status TEXT,PRIMARY KEY(work,revision));
CREATE INDEX pending_tasks ON tasks(work,firstChapter) WHERE status='pending';
CREATE TABLE proposals(work TEXT,id TEXT,status TEXT,summary TEXT,root TEXT REFERENCES objects(hash),candidate TEXT REFERENCES objects(hash),PRIMARY KEY(work,id));
CREATE TABLE memories(work TEXT,id TEXT,data TEXT,legacy INTEGER,PRIMARY KEY(work,id));
CREATE TABLE discussions(work TEXT,id TEXT,data TEXT,pending INTEGER,PRIMARY KEY(work,id));
CREATE TABLE libraries(id TEXT PRIMARY KEY,name TEXT);
CREATE TABLE documents(library TEXT,id TEXT,head TEXT,PRIMARY KEY(library,id));
CREATE TABLE knowledge(library TEXT,document TEXT,id TEXT,data TEXT,PRIMARY KEY(library,document,id));
CREATE TABLE receipts(id TEXT PRIMARY KEY,data TEXT);
''';
