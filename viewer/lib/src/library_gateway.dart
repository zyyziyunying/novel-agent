import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:novel_contracts/novel_contracts.dart';

import 'gateway.dart';

class LibraryResult {
  const LibraryResult(
    this.workspace,
    this.provider,
    this.modelAvailable, {
    this.details = const {},
  });
  final Map<String, WorkDetails> details;
  final LibraryWorkspace workspace;
  final String? provider;
  final bool modelAvailable;
  factory LibraryResult.fromJson(Object? value) {
    final j = object(value, {
      'workspace',
      'provider',
      'modelAvailable',
      'reused',
    });
    if (j['modelAvailable'] is! bool || j['reused'] is! bool) {
      throw const FormatException('需要布尔值');
    }
    return LibraryResult(
      LibraryWorkspace.fromJson(j['workspace']),
      j['provider'] == null ? null : readText(j['provider']),
      j['modelAvailable'],
    );
  }
}

abstract interface class LibraryGateway {
  Future<LibraryResult> load();
  Future<LibraryResult> execute(LibraryCommand command);
  void close();
}

class HttpLibraryGateway implements LibraryGateway {
  HttpLibraryGateway({
    required this.endpoint,
    required this.token,
    http.Client? client,
  }) : _client = client ?? http.Client();
  final Uri endpoint;
  final String token;
  final http.Client _client;
  Map<String, String> get _headers => {
    'content-type': 'application/json',
    'authorization': 'Bearer $token',
  };
  @override
  Future<LibraryResult> load() => _send(
    () => _client.get(endpoint.resolve('/libraryWorkspace'), headers: _headers),
    action: false,
  );
  @override
  Future<LibraryResult> execute(LibraryCommand command) => _send(
    () => _client.post(
      endpoint.resolve('/libraryAction'),
      headers: _headers,
      body: jsonEncode({'data': command.toJson()}),
    ),
    action: true,
  );
  Future<Object?> _request(
    Future<http.Response> Function() send, {
    required bool action,
  }) async {
    late http.Response response;
    try {
      response = await send().timeout(const Duration(seconds: 110));
    } on Object {
      throw GatewayFailure('无法连接 Agent 或等待超时，请检查服务地址与会话令牌。', uncertain: action);
    }
    Object? value;
    try {
      value = jsonDecode(response.body);
    } on FormatException {
      throw GatewayFailure('Agent 响应无法读取。', uncertain: action);
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final j = value is Json ? value : <String, dynamic>{};
      final error = j['error'];
      final message = error is Json ? error['message'] : j['message'];
      throw GatewayFailure(
        message is String ? message : 'Agent 无法完成操作。',
        uncertain: action && response.statusCode >= 500,
      );
    }
    return value;
  }

  Future<LibraryResult> _send(
    Future<http.Response> Function() send, {
    required bool action,
  }) async {
    final value = await _request(send, action: action);
    try {
      return LibraryResult.fromJson(action ? (value as Json)['result'] : value);
    } on Object {
      throw GatewayFailure('Agent 响应不符合多作品工作台契约。', uncertain: action);
    }
  }

  @override
  void close() => _client.close();
}

class WorkDetails {
  WorkDetails(
    this.gateway,
    this.work,
    this.loaded,
    this.empty,
    this.memory, {
    this.covered = 0,
    this.blockers = const [],
    this.itemReviews = const [],
  });
  final int covered;
  final List<String> blockers;
  final List<int> itemReviews;
  final ScopedGateway gateway;
  final String work;
  final Set<String> loaded;
  final Set<String> empty;
  final MemorySnapshot? memory;
}

/// The catalog is metadata. Only mounted editors request immutable chapter
/// versions. An unloaded version must never initialize a text controller.
class ScopedGateway extends HttpLibraryGateway {
  ScopedGateway({required super.endpoint, required super.token, super.client});
  final _watched = <(String, String)>{};
  final _bodies = <(String, String), (String, String)>{};
  final _memories = <String, MemorySnapshot>{};
  final _requests = <String, LibraryCommand>{};
  final _confirmed = <String, BoundReceipt>{};
  Json? _resources;

  void resume(ScopedGateway previous) {
    _watched.addAll(previous._watched);
    _requests.addAll(previous._requests);
  }

  Future<Json> _call(
    String name, {
    Map<String, String>? query,
    LibraryCommand? command,
    Json? request,
  }) async {
    final uri = endpoint.resolve('/v3/$name').replace(queryParameters: query);
    final data = await _request(
      () => command == null && request == null
          ? _client.get(uri, headers: _headers)
          : _client.post(
              uri,
              headers: _headers,
              body: jsonEncode(request ?? command!.toV3()),
            ),
      action: command != null,
    );
    if (data is! Json || data['apiVersion'] != 3 || data['revision'] is! int) {
      throw GatewayFailure('请使用支持版本 3 的 Agent。', uncertain: command != null);
    }
    return data;
  }

  Future<String> chapter(String work, String chapter, String version) async {
    final data = await _call(
      'chapter',
      query: {'work': work, 'chapter': chapter, 'version': version},
    );
    if (data['work'] != work ||
        data['chapter'] != chapter ||
        data['version'] != version) {
      throw const GatewayFailure('返回的章节版本不匹配。');
    }
    return readText(data['body'], allowEmpty: true);
  }

  Future<(String?, String)> preview(String work, String id) async {
    final data = await _call('preview', query: {'work': work, 'id': id});
    if (data['work'] != work || data['id'] != id) {
      throw const GatewayFailure('返回的提案不匹配。');
    }
    return (data['before'] as String?, readText(data['after']));
  }

  Future<Json> workflows(
    String work, {
    String? task,
    WorkflowRequest? command,
  }) async {
    if (command != null && (command.work != work || command.id != task)) {
      throw const GatewayFailure('请求不属于当前作品或任务。');
    }
    final page = await _call(
      'workflow',
      query: command == null ? {'work': work, 'task': ?task} : null,
      request: command?.data,
    );
    if (page['work'] != work ||
        page['task'] != task ||
        page['runs'] is! List ||
        page['count'] is! int ||
        page['covered'] is! int) {
      throw const GatewayFailure('创作任务来源不匹配。');
    }
    final runs = items(page['runs'], (v) => v as Json);
    if (task != null &&
        (runs.length != 1 ||
            runs.single['id'] != task ||
            runs.single['request']['work'] != work ||
            runs.single['request']['id'] != task)) {
      throw const GatewayFailure('返回的任务与目标不匹配。');
    }
    for (final run in runs) {
      if (!workflowKinds.containsKey(run['kind']) ||
          run['steps'] is! List ||
          (run['steps'] as List).any(
            (s) =>
                !workflowRoles.containsKey(s['role']) ||
                !workflowStatuses.containsKey(s['status']),
          )) {
        throw const GatewayFailure('创作步骤格式不兼容。');
      }
    }
    return page;
  }

  Future<Json> impact(String work, {String? trial}) async {
    final page = await _call('impact', query: {'work': work, 'trial': ?trial});
    if (page['work'] != work ||
        page['trial'] != trial ||
        [
          'plans',
          'events',
          'versions',
          'conditions',
          'changes',
          'reviews',
          'chapters',
          'related',
          'blockers',
        ].any((k) => page[k] is! List)) {
      throw const GatewayFailure('影响分析范围或返回内容不符。');
    }
    return page;
  }

  Future<Json> advice(
    String work,
    int revision,
    int number,
    String? trial,
  ) async {
    final request = {
      'work': work,
      'revision': revision,
      'number': number,
      'trial': trial,
    };
    final result = await _call('impact-advice', request: request);
    if (request.entries.any((e) => result[e.key] != e.value) ||
        result['advice'] is! String) {
      throw const GatewayFailure('本次分析依据已变化，请刷新。');
    }
    return result;
  }

  Future<Json> taskDetails(String work, String request, {String? id}) async {
    final data = await _call('task', query: {'work': work, 'request': request});
    final snapshot = TaskSnapshot.fromJson(data['snapshot']);
    if (data['work'] != work ||
        data['request'] != request ||
        snapshot.basis.workId != work ||
        snapshot.data['request'] != request ||
        id != null && id != snapshot.id) {
      throw const GatewayFailure('返回的任务来源不匹配。');
    }
    return data;
  }

  Future<Json> inspectPoint(
    String work,
    int until,
    Map<String, String> query,
  ) async {
    final data = await _call(
      'point',
      query: {...query, 'work': work, 'until': '$until'},
    );
    if (data['work'] != work ||
        data['until'] != until ||
        data['viewpoint'] != query['viewpoint']) {
      throw const GatewayFailure('返回的叙事时点或视角不匹配。');
    }
    return data;
  }

  Future<Json> summaries(String work, int? until) async {
    final data = await _call(
      'summaries',
      query: {'work': work, if (until != null) 'until': '$until'},
    );
    if (data['work'] != work || data['until'] != until) {
      throw const GatewayFailure('返回的作品或截止章不匹配。');
    }
    return data;
  }

  Future<String> derive(Json request) async {
    final data = await _call('derive', request: request);
    if (request.entries.any(
      (e) => !data.containsKey(e.key) || data[e.key] != e.value,
    )) {
      throw const GatewayFailure('摘要来源不匹配。');
    }
    return readText(data['text']);
  }

  Future<Json> story(String work, int number, {String? node}) async {
    final data = await _call(
      'story',
      query: {'work': work, 'number': '$number', 'node': ?node},
    );
    if (data['work'] != work || data['number'] != number) {
      throw const GatewayFailure('返回的剧情来源不匹配。');
    }
    if (data['node'] != null) {
      final item = ChapterNode.fromJson(data['node']);
      if (item.number != number ||
          item.basis.workId != work ||
          node != null && node != item.basis.id) {
        throw const GatewayFailure('记忆节点来源错误。');
      }
    }
    for (final row in data['plans']) {
      ChapterPlan.fromJson(row['plan']);
    }
    return data;
  }

  Future<Proposal> proposal(String work, String id) async {
    final data = await _call('proposal', query: {'work': work, 'id': id});
    final item = WorkProposal.fromJson(data['record']);
    if (item.workId != work || item.proposal.id != id) {
      throw const GatewayFailure('返回的提案不匹配。');
    }
    return item.proposal;
  }

  Future<LibraryResult> watch(String work, Iterable<String> chapters) {
    _watched.addAll(chapters.map((id) => (work, id)));
    return load();
  }

  void _confirm(LibraryCommand command, Json data) {
    final r = BoundReceipt.fromJson(data['receipt']);
    if (r.fingerprint != command.fingerprint ||
        data['requestId'] != command.requestId ||
        r.revision > data['revision'] ||
        jsonEncode(r.target.toJson()) != jsonEncode(command.target.toJson())) {
      throw const GatewayFailure('回执与请求目标不符。', uncertain: true);
    }
    _confirmed[command.requestId] = r;
  }

  @override
  Future<LibraryResult> execute(LibraryCommand command) async {
    _requests[command.requestId] = command;
    try {
      final ack = await _call('action', command: command);
      _confirm(command, ack);
    } on GatewayFailure catch (e) {
      if (!e.uncertain) _requests.remove(command.requestId);
      rethrow;
    } catch (_) {
      throw const GatewayFailure('保存结果无法核对，请刷新。', uncertain: true);
    }
    try {
      final result = await load();
      if (!result.workspace.receipts.containsKey(command.requestId)) {
        throw const FormatException();
      }
      return result;
    } catch (_) {
      throw const GatewayFailure('已提交，读取最新目录失败。请刷新核对回执。', uncertain: true);
    }
  }

  Future<void> _loading = Future.value();
  @override
  Future<LibraryResult> load() {
    final result = _loading.then((_) => _load());
    _loading = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<LibraryResult> _load() async {
    try {
      for (var i = 0; i < 3; i++) {
        final data = await _call('index');
        final revision = integer(data['revision']);
        for (final command in _requests.values.toList()) {
          if (_confirmed.containsKey(command.requestId)) continue;
          final data = await _call('receipt', query: {'id': command.requestId});
          if (data['receipt'] != null) _confirm(command, data);
        }
        if (_confirmed.values.any((r) => r.revision > revision)) continue;
        final resourceRevision = integer(data['resourcesRevision']);
        final resources = _resources?['resourcesRevision'] == resourceRevision
            ? _resources!
            : await _call('resources');
        if (resources['resourcesRevision'] != resourceRevision) continue;
        _resources = resources;
        final details = <String, WorkDetails>{};
        final works = <NovelWork>[];
        for (final w in data['works']) {
          final id = readText(w['id']);
          final loaded = <String>{};
          final empty = <String>{
            for (final pair in data['empty'])
              if (pair[0] == id) readText(pair[1]),
          };
          final chapters = <Chapter>[];
          for (final c in w['chapters']) {
            final ch = readText(c['id']);
            final head = readText(c['head']);
            final key = (id, ch);
            String? body;
            if (_watched.contains(key)) {
              final cached = _bodies[key];
              body = cached?.$1 == head
                  ? cached!.$2
                  : await chapter(id, ch, head);
              _bodies[key] = (head, body);
              loaded.add(ch);
            }
            chapters.add(
              Chapter.fromJson({
                ...c as Json,
                'versions': [
                  for (final v in c['versions'])
                    {'id': v, 'body': v == head ? body ?? '' : ''},
                ],
              }),
            );
          }
          final work = NovelWork(
            id: id,
            title: readText(w['title']),
            knowledgeLinks: items(w['knowledgeLinks'], LibraryLink.fromJson),
            chapters: chapters,
            proposals: [
              for (final p in w['proposals'])
                WorkProposal(
                  workId: id,
                  proposal: Proposal.fromJson({...p as Json, 'body': '…'}),
                  documents: [],
                  discussionSource: null,
                ),
            ],
            memories: [],
            discussions: items(
              resources['discussions'][id] ?? [],
              Discussion.fromJson,
            ),
          );
          works.add(work);
          final memoryId = w['memoryId'];
          MemorySnapshot? memory;
          if (memoryId != null) {
            memory = _memories[id];
            if (memory?.id != memoryId) {
              final m = await _call(
                'memory',
                query: {'work': id, 'id': readText(memoryId)},
              );
              memory = MemorySnapshot.fromJson(m['memory']);
              if (m['work'] != id || memory.id != memoryId) {
                throw const FormatException();
              }
              _memories[id] = memory;
            }
            if (!sameHeads(memory!.sourceHeads, work.currentHeads)) {
              throw const FormatException();
            }
          }
          details[id] = WorkDetails(
            this,
            id,
            loaded,
            empty,
            memory,
            covered: integer(w['covered'] ?? 0),
            blockers: items(w['blockers'] ?? [], readText),
            itemReviews: items(w['itemReviews'] ?? [], integer),
          );
        }
        final view = LibraryWorkspace(
          revision: revision,
          works: works,
          libraries: items(resources['libraries'], KnowledgeLibrary.fromJson),
          receipts: {
            ...(resources['receipts'] as Json).map(
              (k, v) => MapEntry(k, BoundReceipt.fromJson(v)),
            ),
            for (final r in _confirmed.entries)
              if (r.value.revision <= revision) r.key: r.value,
          },
        );
        _requests.removeWhere((id, _) => view.receipts.containsKey(id));
        return LibraryResult(
          view,
          data['provider'],
          data['provider'] != null,
          details: details,
        );
      }
      throw const GatewayFailure('资料正在更新，请刷新目录。');
    } on GatewayFailure {
      rethrow;
    } catch (_) {
      throw const GatewayFailure('Agent 目录或详情不符合版本 3 契约。');
    }
  }
}
