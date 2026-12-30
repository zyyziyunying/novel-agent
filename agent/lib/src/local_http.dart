import 'dart:convert';
import 'dart:io';

import 'package:genkit/io.dart';
import 'package:novel_contracts/novel_contracts.dart';

import 'library_service.dart';
import 'model_settings.dart';
import 'sqlite_library.dart';

Future<void> handleLocalRequest(
  HttpRequest request, {
  required GenkitRouter router,
  Future<bool> Function(HttpRequest request)? scoped,
  required Future<Json> Function() snapshot,
  required String snapshotPath,
  required String origin,
  required String token,
}) async {
  try {
    final response = request.response;
    response.headers.contentType = ContentType.json;
    final callers = request.headers['origin'];
    final authorizations = request.headers['authorization'];
    if ((callers?.length ?? 0) > 1 || (authorizations?.length ?? 0) > 1) {
      response.statusCode = 400;
      response.write(
        jsonEncode({
          'error': {'message': 'Origin 和 Authorization 请求头不能重复。'},
        }),
      );
      await response.close();
      return;
    }
    final caller = callers?.single;
    if (caller != null && caller != origin) {
      response.statusCode = 403;
      response.write(
        jsonEncode({
          'error': {'message': '不允许这个工作台来源。'},
        }),
      );
      await response.close();
      return;
    }
    if (caller == origin) {
      response.headers.set('access-control-allow-origin', origin);
      response.headers.set('vary', 'Origin');
      response.headers.set(
        'access-control-allow-headers',
        'authorization,content-type',
      );
      response.headers.set('access-control-allow-methods', 'GET,POST,OPTIONS');
    }
    if (request.method == 'OPTIONS') {
      response.statusCode = 204;
      await response.close();
      return;
    }
    if (authorizations?.single != 'Bearer $token') {
      response.statusCode = 401;
      response.write(
        jsonEncode({
          'error': {'message': '会话令牌不正确，请使用 Agent 启动时显示的令牌。'},
        }),
      );
      await response.close();
      return;
    }
    if (request.method == 'GET' && request.uri.path == snapshotPath) {
      response.write(jsonEncode(await snapshot()));
      await response.close();
      return;
    }
    if (scoped != null && await scoped(request)) return;
    if (await router.handleHttpRequest(request)) return;
    response.statusCode = 404;
    response.write(
      jsonEncode({
        'error': {'message': '接口不存在。'},
      }),
    );
    await response.close();
  } on Object {
    try {
      request.response.statusCode = 500;
      request.response.write(
        jsonEncode({
          'error': {'message': '读取或处理工作区失败。'},
        }),
      );
    } on Object {
      // The response may already be committed or the client disconnected.
    }
    try {
      await request.response.close();
    } on Object {
      // A failed cleanup must not escape this unawaited request handler.
    }
  }
}

Future<bool> handleScoped(
  HttpRequest request,
  SqliteLibrary store,
  LibraryService service,
) async {
  final path = request.uri.path;
  if (!path.startsWith('/v3/')) return false;
  final response = request.response;
  final params = request.uri.queryParameters;
  try {
    Json result;
    switch ((request.method, path)) {
      case ('GET', '/v3/author'):
        result = store.authorView(
          readText(params['work']),
          request: params['request'],
        );
      case ('POST', '/v3/author'):
        final q = AuthorRequest.fromJson(
          jsonDecode(await utf8.decoder.bind(request).join()),
        );
        result = {'result': await store.author(q, background: true)};
      case ('GET', modelSettingsPath):
        result = store
            .readSettings(SettingsQuery.fromJson(params), service.model)
            .data;
      case ('POST', modelSettingsPath):
        final j = jsonDecode(await utf8.decoder.bind(request).join());
        result = store
            .changeSettings(SettingsChange.fromJson(j), service.model)
            .data;
      case ('POST', modelPreviewPath):
        final j = jsonDecode(await utf8.decoder.bind(request).join());
        result = store
            .previewSettings(SettingsPreviewRequest.fromJson(j), service.model)
            .data;
      case ('GET', '/v3/model-result'):
        result = store.derivedReceipt(
          params['work'],
          readText(params['request']),
        );
      case ('GET', '/v3/model-history'):
        result = store.modelHistory(params['work'], before: params['before']);
      case ('GET', '/v3/model-command'):
        result = store.modelCommand(
          readText(params['work']),
          readText(params['request']),
        );
      case ('GET', '/v3/model-binding'):
        result = store.bindingDetails(
          readText(params['id']),
          work: params['work'],
          inputs: params['inputs'] == 'true',
        );
      case ('GET', '/v3/model-origin'):
        final work = readText(params['work']);
        result = {
          'origin': store.productOrigin(
            work,
            readText(params['kind']),
            readText(params['product']),
          ),
        };
      case ('GET', '/v3/index'):
        result = {
          ...store.index(),
          if (store.authorLab) 'authorLab': true,
          'provider': service.model?.name,
        };
      case ('GET', '/v3/resources'):
        result = {
          'resourcesRevision': store.resourceRevision,
          ...store.resources(),
        };
      case ('GET', '/v3/summaries'):
        result = store.summaries(
          readText(params['work']),
          until: params['until'] == null
              ? null
              : integer(int.parse(params['until']!), minimum: 1),
        );
      case ('POST', '/v3/derive'):
        final data = jsonDecode(await utf8.decoder.bind(request).join());
        if (data is! Json) throw const FormatException('需要摘要请求');
        if (params.containsKey('requestId')) {
          if (data.containsKey('requestId')) {
            throw const FormatException('重复请求编号');
          }
          data['requestId'] = readText(params['requestId']);
        }
        result = await store.derive(data, service.model);
      case ('GET', '/v3/workflow'):
        result = store.workflows(
          readText(params['work']),
          task: params['task'],
        );
      case ('POST', '/v3/workflow'):
        final requestData = WorkflowRequest.fromJson(
          jsonDecode(await utf8.decoder.bind(request).join()),
        );
        if (params.containsKey('async') &&
            !{'true', 'false'}.contains(params['async'])) {
          throw const FormatException('异步受理参数无效');
        }
        final background = params['async'] == 'true';
        result = await store.runWorkflow(
          requestData,
          service,
          asyncRequest: background,
        );
        if (background && result['runs'].single['active'] == true) {
          response.statusCode = HttpStatus.accepted;
        }
      case ('GET', '/v3/task'):
        result = store.taskDetails(
          readText(params['work']),
          readText(params['request']),
        );
      case ('GET', '/v3/point'):
        result = store.inspectPoint(
          readText(params['work']),
          int.parse(readText(params['until'])),
          viewer: params['viewpoint'],
          subject: params['subject'],
          forecast: params['forecast'] == null
              ? null
              : int.parse(params['forecast']!),
        );
      case ('POST', '/v3/impact-advice'):
        final raw = jsonDecode(await utf8.decoder.bind(request).join());
        if (raw is! Json) throw const FormatException('影响请求无效');
        if (params.containsKey('requestId')) {
          if (raw.containsKey('requestId')) {
            throw const FormatException('重复请求编号');
          }
          raw['requestId'] = readText(params['requestId']);
        }
        final data = object(raw, {
          'work',
          'revision',
          'number',
          'trial',
          if (raw.containsKey('requestId')) 'requestId',
          if (raw.containsKey('modelSettings')) 'modelSettings',
        });
        result = await store.impactAdvice(
          readText(data['work']),
          integer(data['revision']),
          integer(data['number'], minimum: 1),
          data['trial'] == null ? null : readText(data['trial']),
          service.model,
          requestId: data.containsKey('requestId')
              ? readText(data['requestId'])
              : null,
          modelSettings: data.containsKey('modelSettings')
              ? GenerationSettings.fromJson(data['modelSettings'])
              : null,
        );
      case ('GET', '/v3/impact'):
        result = store.impacts(
          readText(params['work']),
          trial: params['trial'],
        );
      case ('GET', '/v3/story'):
        result = store.story(
          readText(params['work']),
          int.parse(readText(params['number'])),
          historical: params['node'],
        );
      case ('GET', '/v3/memory'):
        result = {
          'work': readText(params['work']),
          'memory': store.memory(
            readText(params['work']),
            readText(params['id']),
          ),
        };
      case ('GET', '/v3/preview'):
        result = store.preview(
          readText(params['work']),
          readText(params['id']),
        );
      case ('GET', '/v3/chapter'):
        final work = readText(params['work']);
        final chapter = readText(params['chapter']);
        final version = readText(params['version']);
        result = {
          'work': work,
          'chapter': chapter,
          'version': version,
          'body': store.body(work, chapter, version),
        };
      case ('GET', '/v3/proposal'):
        final work = readText(params['work']);
        final record = store.proposal(work, readText(params['id']));
        result = {'record': record.toJson()};
      case ('GET', '/v3/receipt'):
        final id = readText(params['id']);
        result = {'requestId': id, 'receipt': store.receipt(id)?.toJson()};
      case ('POST', '/v3/action'):
        final data = jsonDecode(await utf8.decoder.bind(request).join());
        final command = LibraryCommand.fromV3(data);
        final change = await service.executeChange(command);
        final id = command.requestId;
        final receipt = store.receipt(id)!;
        result = {
          'requestId': id,
          'receipt': receipt.toJson(),
          'reused': change['reused'],
          'change': store.change(command, receipt),
          'bindingId': ?store.actionBinding(id),
        };
      default:
        return false;
    }
    response.write(
      jsonEncode({'apiVersion': 3, 'revision': store.revision, ...result}),
    );
  } on SettingsRevisionConflict catch (e) {
    response.statusCode = 409;
    response.write(jsonEncode({...e.toJson(), 'message': '配置已更新，请刷新后重试。'}));
  } on SettingsValidationFailure catch (e) {
    response.statusCode = 400;
    response.write(
      jsonEncode({
        'code': 'invalid_settings',
        'message': '参数不兼容',
        'preview': e.preview.data,
      }),
    );
  } on LibraryFailure catch (e) {
    response.statusCode = e.code.contains('conflict') ? 409 : 400;
    response.write(jsonEncode({'code': e.code, 'message': e.message}));
  } on FormatException catch (e) {
    response.statusCode = 400;
    response.write(jsonEncode({'message': e.message}));
  }
  await response.close();
  return true;
}
