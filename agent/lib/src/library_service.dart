import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:novel_contracts/novel_contracts.dart';

import 'library_repository.dart';
import 'model.dart';
import 'knowledge_reader.dart';
import 'repository.dart';
import 'service.dart';
import 'sqlite_library.dart';

part 'library_discussion.dart';

const _bodyOperations = {
  'createChapter',
  'proposeChapter',
  'proposeEdit',
  'saveChapter',
  'restoreVersion',
  'acceptProposal',
  'rejectProposal',
  'rebuildMemory',
  'confirmReview',
};
const _modelOperations = {'proposeChapter', 'proposeEdit', 'rebuildMemory'};

class LibraryFailure implements Exception {
  const LibraryFailure(this.code, this.message);
  final String code;
  final String message;
}

class LibraryService {
  LibraryService(this.repository, {this._model});
  final LibraryRepository repository;
  final NovelModel? _model;
  NovelModel? get model => repository is SqliteLibrary
      ? (repository as SqliteLibrary).scopedModel ?? _model
      : _model;
  Future<void> _tail = Future.value();
  final Map<String, (String, Future<Json>)> _inFlight = {};
  Future<void>? _initialization;
  final _building = <String>{};

  Future<void> initialize() => _initialization ??= _locked(_recoverDiscussions);

  Future<T> _locked<T>(Future<T> Function() work) {
    final future = _tail.then((_) => work());
    _tail = future.then<void>((_) {}, onError: (Object _) {});
    return future;
  }

  Future<Json> snapshot() async {
    await initialize();
    return _locked(() async => _result(await repository.load()));
  }

  Json _result(LibraryWorkspace workspace, {bool reused = false}) => {
    'workspace': workspace.toJson(),
    'provider': model?.name,
    'modelAvailable': model != null,
    'reused': reused,
  };

  Future<Json> execute(LibraryCommand command) async {
    final result = await executeChange(command);
    if (repository is! SqliteLibrary) return result;
    return {...await snapshot(), 'reused': result['reused']};
  }

  Future<Json> executeChange(LibraryCommand command) async {
    await initialize();
    final store = repository;
    if (store is SqliteLibrary) store.checkRunId(command);
    if (store is SqliteLibrary &&
        command.operation != 'sendDiscussionMessage') {
      final prior = store.receipt(command.requestId);
      if (prior != null) {
        if (prior.fingerprint != command.fingerprint) {
          throw const LibraryFailure('request_conflict', '同一个请求编号不能用于不同操作。');
        }
        return {'reused': true};
      }
    }
    if (store is SqliteLibrary &&
        store.authorLab &&
        {'acceptProposal', 'rejectProposal'}.contains(command.operation)) {
      final decision = store.authorDecision(command);
      if (decision != null) return decision;
    }
    final result = await (store is SqliteLibrary
        ? store.bindCommand(command, model, () => _execute(command))
        : _execute(command));
    return store is SqliteLibrary ? {'reused': result['reused']} : result;
  }

  Future<LibraryWorkspace> _load(LibraryCommand command) async {
    final store = repository;
    return store is SqliteLibrary ? store.forCommand(command) : store.load();
  }

  Future<Json> _execute(LibraryCommand command) {
    final fingerprint = command.fingerprint;
    final pending = _inFlight[command.requestId];
    if (pending != null) {
      if (pending.$1 != fingerprint) {
        return Future.error(
          const LibraryFailure('request_conflict', '同一个请求编号不能用于不同操作。'),
        );
      }
      return pending.$2;
    }
    final sql = repository;
    final rebuilding =
        sql is SqliteLibrary &&
        {'rebuildMemory', 'reextractMemory'}.contains(command.operation);
    if (!rebuilding &&
        !_modelOperations.contains(command.operation) &&
        command.operation != 'sendDiscussionMessage') {
      return _locked(() async {
        final store = repository;
        if (storyOperations.contains(command.operation) ||
            impactOperations.contains(command.operation)) {
          if (store is! SqliteLibrary) {
            throw const LibraryFailure(
              'operation_unavailable',
              '剧情功能需要 SQLite 工作区。',
            );
          }
          final prior = store.receipt(command.requestId);
          if (prior != null) {
            if (prior.fingerprint != fingerprint) {
              throw const LibraryFailure('request_conflict', '重复编号与原请求不符。');
            }
            return {'reused': true};
          }
          if (impactOperations.contains(command.operation)) {
            store.saveImpact(command);
          } else {
            store.saveStory(command);
          }
          return {'reused': false};
        }
        if (store is SqliteLibrary &&
            {
              'saveChapter',
              'restoreVersion',
              'saveDocument',
            }.contains(command.operation)) {
          return {'reused': store.edit(command, fingerprint)};
        }
        final base = await _load(command);
        if (_check(base, command, fingerprint)) {
          return _result(base, reused: true);
        }
        final (works, libraries) = _bodyOperations.contains(command.operation)
            ? (await _applyBody(base, command), base.libraries)
            : command.operation == 'createDiscussion' ||
                  command.operation == 'adoptDiscussionMessage'
            ? _applyDiscussion(base, command)
            : _apply(base, command);
        return _commit(base, command, fingerprint, works, libraries);
      });
    }
    final future = rebuilding
        ? _buildNodes(sql, command)
        : command.operation == 'sendDiscussionMessage'
        ? _sendDiscussion(command, fingerprint)
        : _generate(command, fingerprint);
    _inFlight[command.requestId] = (fingerprint, future);
    unawaited(
      future.then<void>(
        (_) => _inFlight.remove(command.requestId),
        onError: (Object _) => _inFlight.remove(command.requestId),
      ),
    );
    return future;
  }

  Future<Json> _buildNodes(SqliteLibrary store, LibraryCommand c) async {
    final work = c.target.workId!;
    final extractor = model;
    if (extractor == null) {
      throw const LibraryFailure('model_unavailable', '未配置模型，已保存的正文与规划不受影响。');
    }
    if (!_building.add(work)) {
      throw const LibraryFailure('memory_busy', '本作品正在补建记忆。');
    }
    try {
      // Start after earlier mutations, release the queue before awaiting the
      // model. Every chapter commit still rechecks its source revision.
      return await store.rebuild(
        c,
        extractor,
        serialize: (step) => _locked(() async => step()),
      );
    } finally {
      _building.remove(work);
    }
  }

  bool _check(
    LibraryWorkspace base,
    LibraryCommand command,
    String fingerprint,
  ) {
    final receipt = base.receipts[command.requestId];
    if (receipt != null) {
      if (receipt.fingerprint != fingerprint) {
        throw const LibraryFailure('request_conflict', '同一个请求编号不能用于不同操作。');
      }
      return true;
    }
    if (base.revision != command.expectedRevision) {
      throw const LibraryFailure('version_conflict', '工作区已发生变化，请刷新后重新操作。');
    }
    try {
      base.validateTarget(command.target);
    } on FormatException {
      throw const LibraryFailure('target_missing', '请求指定的目标不存在。');
    }
    return false;
  }

  Future<Json> _generate(LibraryCommand command, String fingerprint) async {
    final base = await _locked(() => _load(command));
    if (_check(base, command, fingerprint)) return _result(base, reused: true);
    if (model == null) {
      throw const LibraryFailure('model_unavailable', '未配置模型，作品与资料读写仍可使用。');
    }
    final works = await _applyBody(base, command);
    return _locked(() async {
      final store = repository;
      final current = store is SqliteLibrary
          ? store.forCommand(command, verifyOnly: true)
          : await _load(command);
      if (_check(current, command, fingerprint)) {
        return _result(current, reused: true);
      }
      // A failed re-extraction can invalidate a memory without publishing a
      // new business revision. Check its pointer independently.
      final w = command.target.workId!;
      if (repository is SqliteLibrary &&
          base.workView(w).currentMemory?.id !=
              current.workView(w).currentMemory?.id) {
        throw const LibraryFailure('version_conflict', '生成期间记忆依据已改变。');
      }
      if (repository case final SqliteLibrary sql) {
        final created = works
            .firstWhere((work) => work.id == w)
            .proposals
            .last
            .proposal;
        sql.verifyProposal(created.context, current, w);
      }
      return _commit(base, command, fingerprint, works, base.libraries);
    });
  }

  Future<List<NovelWork>> _applyBody(
    LibraryWorkspace base,
    LibraryCommand command,
  ) async {
    final owner = base.work(command.target.workId!);
    final sql = repository;
    List<Json> plansFor(String? chapter) {
      final number =
          owner.chapters.where((c) => c.id == chapter).firstOrNull?.number ??
          owner.chapters.length + 1;
      return sql is SqliteLibrary ? sql.chosen(owner.id, number) : [];
    }

    if (sql is SqliteLibrary) {
      if (command.operation == 'confirmReview') {
        sql.guardReview(owner.id, command.payload['chapterId']);
      }
      if (command.operation == 'proposeChapter') sql.guardNext(owner.id);
    }
    if (command.operation == 'acceptProposal') {
      final proposed = owner.proposals
          .where((p) => p.proposal.id == command.payload['proposalId'])
          .firstOrNull;
      if (proposed != null && sql is SqliteLibrary) {
        final p = proposed.proposal;
        if (!p.baseHeads.containsKey(p.chapterId)) sql.guardNext(owner.id);
        if (p.context.containsKey('taskSnapshotId')) {
          sql.verifyProposal(p.context, base, owner.id);
        } else if (proposed.discussionSource == null) {
          if (p.context.containsKey('selectedPlans') &&
              p.context['memory']?['id'] !=
                  base.workView(owner.id).currentMemory?.id) {
            throw const LibraryFailure('version_conflict', '章末记忆依据已变化，请重新生成。');
          }
          if (jsonEncode(p.context['selectedPlans'] ?? []) !=
              jsonEncode(plansFor(p.chapterId))) {
            throw const LibraryFailure(
              'version_conflict',
              '本章已选规划发生变化，请核对后重新生成。',
            );
          }
        }
      }
      if (proposed != null && !base.isBasisCurrent(proposed.basis)) {
        throw const LibraryFailure(
          'version_conflict',
          '提案所依据的正文或采用资料版本已改变，请重新生成。',
        );
      }
    }
    // Reuse the body transaction engine on one isolated domain view. Its
    // temporary receipt is discarded; only the format 2 commit below persists.
    final view = InMemoryWorkspaceRepository(base.workView(owner.id));
    final engine = NovelService(
      view,
      model,
      hasBlank: sql is SqliteLibrary ? sql.hasBlank(owner.id) : null,
      prepareTask: sql is! SqliteLibrary
          ? null
          : (selection) async {
              try {
                return await sql.prepareTask(
                  base,
                  command,
                  model!,
                  selection: selection,
                );
              } on LibraryFailure catch (e) {
                throw NovelFailure(e.code, e.message);
              }
            },
      invokeTask: sql is SqliteLibrary
          ? (snapshot, run) async {
              try {
                return await sql.invokeTask(
                  snapshot,
                  run,
                  withhold: command.payload['withhold'],
                );
              } on LibraryFailure catch (e) {
                throw NovelFailure(e.code, e.message);
              }
            }
          : null,
      contextMetadata: {
        'workId': owner.id,
        if (sql is SqliteLibrary &&
            {'proposeChapter', 'proposeEdit'}.contains(command.operation))
          'selectedPlans': plansFor(command.payload['chapterId']),
        'basis': base.captureBasis(owner.id).toJson(),
        'knowledgeDocuments': [
          for (final ref in owner.adoptedDocuments)
            {
              ...ref.toJson(),
              'libraryName': base.library(ref.libraryId).name,
              'version': base.documentVersion(ref).toJson(),
            },
        ],
      },
    );
    try {
      await engine.execute(
        NovelCommand(
          requestId: command.requestId,
          expectedRevision: base.revision,
          operation: command.operation,
          payload: command.payload,
        ),
      );
    } on NovelFailure catch (failure) {
      throw LibraryFailure(failure.code, failure.message);
    }
    final changed = await view.load();
    final replacement = NovelWork(
      id: owner.id,
      title: owner.title,
      knowledgeLinks: owner.knowledgeLinks,
      chapters: changed.chapters,
      memories: changed.memories,
      proposals: [
        for (final proposal in changed.proposals)
          WorkProposal(
            workId: owner.id,
            proposal: proposal,
            documents:
                owner.proposals
                    .where((p) => p.proposal.id == proposal.id)
                    .firstOrNull
                    ?.documents ??
                owner.adoptedDocuments,
            discussionSource: owner.proposals
                .where((p) => p.proposal.id == proposal.id)
                .firstOrNull
                ?.discussionSource,
          ),
      ],
      discussions: owner.discussions,
    );
    return [
      for (final work in base.works) work.id == owner.id ? replacement : work,
    ];
  }

  Future<Json> _commit(
    LibraryWorkspace base,
    LibraryCommand command,
    String fingerprint,
    List<NovelWork> works,
    List<KnowledgeLibrary> libraries,
  ) async {
    LibraryWorkspace next;
    try {
      next = LibraryWorkspace(
        revision: base.revision + 1,
        works: works,
        libraries: libraries,
        receipts: {
          ...base.receipts,
          command.requestId: BoundReceipt(
            fingerprint: fingerprint,
            revision: base.revision + 1,
            target: command.target,
          ),
        },
      );
    } on FormatException {
      throw const LibraryFailure('invalid_reference', '资料包含不存在的来源或关联。');
    }
    try {
      final store = repository;
      if (store is SqliteLibrary) {
        store.saveChanges(base, next, command);
      } else {
        await store.save(next, base.revision);
      }
    } on LibraryRepositoryConflict {
      throw const LibraryFailure('version_conflict', '工作区已发生变化，操作未应用。');
    }
    return _result(next);
  }

  (List<NovelWork>, List<KnowledgeLibrary>) _apply(
    LibraryWorkspace base,
    LibraryCommand command,
  ) {
    final payload = command.payload;
    var works = base.works;
    var libraries = base.libraries;
    switch (command.operation) {
      case 'createWork':
        final id = payload['id'] as String;
        if (works.any((w) => w.id == id)) {
          throw const LibraryFailure('target_exists', '作品编号已存在。');
        }
        works = [
          ...works,
          NovelWork(
            id: id,
            title: payload['title'],
            knowledgeLinks: [],
            chapters: [],
            proposals: [],
            memories: [],
            discussions: [],
          ),
        ];
      case 'renameWork':
      case 'setKnowledgeLinks':
        final owner = base.work(command.target.workId!);
        final renamed = NovelWork(
          id: owner.id,
          title: command.operation == 'renameWork'
              ? payload['title']
              : owner.title,
          knowledgeLinks: command.operation == 'setKnowledgeLinks'
              ? (payload['links'] as List).map(LibraryLink.fromJson).toList()
              : owner.knowledgeLinks,
          chapters: owner.chapters,
          proposals: owner.proposals,
          memories: owner.memories,
          discussions: owner.discussions,
        );
        works = [
          for (final work in works) work.id == owner.id ? renamed : work,
        ];
      case 'createLibrary':
        final id = payload['id'] as String;
        if (libraries.any((l) => l.id == id)) {
          throw const LibraryFailure('target_exists', '知识库编号已存在。');
        }
        libraries = [
          ...libraries,
          KnowledgeLibrary(id: id, name: payload['name'], documents: []),
        ];
      case 'renameLibrary':
      case 'saveDocument':
        final owner = base.library(command.target.libraryId!);
        final replacement = KnowledgeLibrary(
          id: owner.id,
          name: command.operation == 'renameLibrary'
              ? payload['name']
              : owner.name,
          documents: command.operation == 'saveDocument'
              ? _saveDocument(owner, payload)
              : owner.documents,
        );
        libraries = [
          for (final library in libraries)
            library.id == owner.id ? replacement : library,
        ];
      default:
        throw const LibraryFailure('operation_unavailable', '该操作将在后续里程碑接入。');
    }
    return (works, libraries);
  }

  List<KnowledgeDocument> _saveDocument(
    KnowledgeLibrary library,
    Json payload,
  ) {
    final id = payload['documentId'] as String;
    final previous = payload['expectedVersionId'] as String?;
    final version = KnowledgeVersion.fromJson(payload['version']);
    final existing = library.documents.where((d) => d.id == id).firstOrNull;
    if (existing == null ? previous != null : previous != existing.head) {
      throw const LibraryFailure('version_conflict', '资料版本已改变，请刷新后重新操作。');
    }
    if (existing?.versions.any((v) => v.id == version.id) ?? false) {
      throw const LibraryFailure('version_conflict', '新资料版本编号已使用。');
    }
    final replacement = KnowledgeDocument(
      id: id,
      head: version.id,
      versions: [...?existing?.versions, version],
    );
    return [
      for (final document in library.documents)
        if (document.id != id) document else replacement,
      if (existing == null) replacement,
    ];
  }
}
