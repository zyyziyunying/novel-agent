import 'dart:convert';
import 'dart:math';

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
        code: j['code'] is String ? j['code'] : null,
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

  bool authorLab = false;
  AuthorRequest? pendingAuthor;
  Future<Json> authorView(String work) async {
    final q = pendingAuthor;
    final result = await _call(
      'author',
      query: {'work': work, if (q?.work == work) 'request': q!.id},
    );
    if (result['work'] != work) throw const GatewayFailure('工作稿归属不符。');
    if (q != null &&
        result['receipt']?['request'] == q.id &&
        pendingAuthor == q) {
      pendingAuthor = null;
    }
    return result;
  }

  Future<void> submitAuthor(AuthorRequest q) async {
    if (pendingAuthor != null && pendingAuthor != q) {
      throw const GatewayFailure('请先核对原操作。');
    }
    pendingAuthor = q;
    try {
      final r = await _call('author', request: q.data);
      if (r['result']?['request'] != q.id || r['result']?['work'] != q.work) {
        throw const GatewayFailure('原操作待核对。', uncertain: true);
      }
      pendingAuthor = null;
    } on GatewayFailure catch (e) {
      if (!e.uncertain) pendingAuthor = null;
      rethrow;
    }
  }

  Object settingsSession = Object();

  // Client request IDs must also be distinct in two tabs opened together.
  String nextModelRequest() =>
      'gen-${DateTime.now().microsecondsSinceEpoch}-${Random.secure().nextInt(1 << 30)}';

  void resume(ScopedGateway previous) {
    settingsSession = previous.settingsSession;
    pendingAuthor = previous.pendingAuthor;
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
    final writing =
        command != null ||
        request != null &&
            name != 'model-settings/preview' &&
            request['cachedOnly'] != true;
    final data = await _request(
      () => command == null && request == null
          ? _client.get(uri, headers: _headers)
          : _client.post(
              uri,
              headers: _headers,
              body: jsonEncode(request ?? command!.toV3()),
            ),
      action: writing,
    );
    if (data is! Json || data['apiVersion'] != 3 || data['revision'] is! int) {
      throw GatewayFailure('请使用支持版本 3 的 Agent。', uncertain: writing);
    }
    return data;
  }

  Json _payload(Json response) => {...response}
    ..remove('apiVersion')
    ..remove('revision');

  Future<SettingsCatalog> modelSettings({String? work, String? version}) async {
    final query = SettingsQuery.fromJson({'work': ?work, 'version': ?version});
    final result = SettingsCatalog.fromJson(
      _payload(
        await _call('model-settings', query: query.data.cast<String, String>()),
      ),
    );
    if (result.data['work'] != work ||
        result.selected.id != (version ?? result.data['activeVersion'])) {
      throw const GatewayFailure('方案或作品与请求不一致。');
    }
    return result;
  }

  Future<SettingsCatalog> changeSettings(SettingsChange change) async {
    final page = await _call('model-settings', request: change.data);
    late final SettingsCatalog result;
    try {
      result = SettingsCatalog.fromJson(_payload(page));
    } on Object {
      throw const GatewayFailure('配置回执无法读取，请按原编号核对。', uncertain: true);
    }
    if (result.data['work'] != change.data['work'] ||
        result.data['configRevision'] <=
            change.data['expectedConfigRevision']) {
      throw const GatewayFailure('配置回执不匹配，请读取最新方案。', uncertain: true);
    }
    return result;
  }

  Future<SettingsPreview> previewSettings(
    SettingsPreviewRequest request,
  ) async {
    final preview = SettingsPreview.fromJson(
      _payload(await _call('model-settings/preview', request: request.data)),
    );
    if (preview.data['work'] != request.work ||
        preview.data['kind'] != request.kind ||
        preview.data['requestDigest'] != request.digest) {
      throw const GatewayFailure('预览范围已改变，请重新核对。');
    }
    return preview;
  }

  Future<Json> modelBinding(
    String id, {
    String? work,
    bool inputs = false,
  }) async {
    final result = _payload(
      await _call(
        'model-binding',
        query: {'work': ?work, 'id': id, if (inputs) 'inputs': 'true'},
      ),
    );
    if (result['id'] != id ||
        result['work'] != work ||
        result['attempts'] is! List ||
        result['preview']?['work'] != work) {
      throw const GatewayFailure('调用记录来源不符。');
    }
    return result;
  }

  Future<Json?> modelOrigin(String work, String kind, String product) async {
    final page = await _call(
      'model-origin',
      query: {'work': work, 'kind': kind, 'product': product},
    );
    return page['origin'] as Json?;
  }

  Future<Json> modelHistory({String? work, String? before}) async {
    final page = await _call(
      'model-history',
      query: {'work': ?work, 'before': ?before},
    );
    if (page['work'] != work ||
        page['records'] is! List ||
        (page['records'] as List).any((v) => v['work'] != work)) {
      throw const GatewayFailure('历史记录不属于当前范围。');
    }
    return page;
  }

  Future<Json?> modelRequest(String work, String requestId) async {
    final page = await _call(
      'model-command',
      query: {'work': work, 'request': requestId},
    );
    if (page['work'] != work || page['request'] != requestId) {
      throw const GatewayFailure('返回的请求身份不符。');
    }
    return page['command'];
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
    bool asyncRequest = false,
  }) async {
    if (command != null && (command.work != work || command.id != task)) {
      throw const GatewayFailure('请求不属于当前作品或任务。');
    }
    final page = await _call(
      'workflow',
      query: command == null
          ? {'work': work, 'task': ?task}
          : asyncRequest
          ? {'async': 'true'}
          : null,
      request: command?.data,
    );
    if (page['work'] != work ||
        page['task'] != task ||
        page['runs'] is! List ||
        page['count'] is! int ||
        page['covered'] is! int) {
      throw GatewayFailure('创作任务来源不匹配。', uncertain: command != null);
    }
    final runs = items(page['runs'], (v) => v as Json);
    if (task != null &&
        (runs.length != 1 ||
            runs.single['id'] != task ||
            runs.single['request']['work'] != work ||
            runs.single['request']['id'] != task)) {
      throw GatewayFailure('返回的任务与目标不匹配。', uncertain: command != null);
    }
    for (final run in runs) {
      if (!workflowKinds.containsKey(run['kind']) ||
          run['steps'] is! List ||
          (run['steps'] as List).any(
            (s) =>
                !workflowRoles.containsKey(s['role']) ||
                !workflowStatuses.containsKey(s['status']),
          )) {
        throw GatewayFailure('创作步骤格式不兼容。', uncertain: command != null);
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

  // Keep legacy payloads unchanged. A lost response is followed by a GET
  // using the original ID, never a second generation request.
  Future<Json> _generate(String path, Json body, String? work) async {
    final id = nextModelRequest();
    try {
      return await _call(path, request: body, query: {'requestId': id});
    } on GatewayFailure catch (e) {
      if (!e.uncertain) rethrow;
      try {
        final receipt = await _call(
          'model-result',
          query: {'work': ?work, 'request': id},
        );
        if (receipt['work'] == work &&
            receipt['requestId'] == id &&
            receipt['result'] is Json) {
          return {
            ...receipt['result'] as Json,
            'bindingId': receipt['bindingId'],
            'replayed': true,
          };
        }
      } on Object {
        // No receipt, offline, malformed or unauthenticated: remain uncertain.
      }
      throw GatewayFailure('结果尚未确认。请在模型调用记录中核对编号 $id，避免重复生成。', uncertain: true);
    }
  }

  Future<Json> advice(
    String work,
    int revision,
    int number,
    String? trial, {
    GenerationSettings? settings,
  }) async {
    final request = {
      'work': work,
      'revision': revision,
      'number': number,
      'trial': trial,
    };
    final result = await _generate('impact-advice', {
      ...request,
      'modelSettings': ?settings?.data,
    }, work);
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

  Future<String> derive(Json request) async =>
      (await deriveResult(request))['text'];

  Future<Json> deriveResult(
    Json request, {
    GenerationSettings? settings,
    bool recompute = false,
    bool cachedOnly = false,
    String? documentWork,
  }) async {
    final data = cachedOnly
        ? await _call('derive', request: {...request, 'cachedOnly': true})
        : await _generate('derive', {
            ...request,
            'modelSettings': ?settings?.data,
            if (recompute) 'recompute': true,
          }, request['work'] ?? documentWork);
    if (request.entries.any(
      (e) => !data.containsKey(e.key) || data[e.key] != e.value,
    )) {
      throw const GatewayFailure('摘要来源不匹配。');
    }
    readText(data['text']);
    return data;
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
      if (!e.uncertain) {
        _requests.remove(command.requestId);
      } else if (const {
        'proposeEdit',
        'proposeChapter',
        'rebuildMemory',
        'reextractMemory',
        'sendDiscussionMessage',
      }.contains(command.operation)) {
        try {
          final latest = await load();
          if (latest.workspace.receipts[command.requestId]?.fingerprint ==
              command.fingerprint) {
            return latest;
          }
        } on Object {
          // A failed read cannot establish whether a write was committed.
        }
        throw const GatewayFailure('结果待确认，请重连或刷新并核对记录。未自动重发。', uncertain: true);
      }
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
        authorLab = data['authorLab'] == true;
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
