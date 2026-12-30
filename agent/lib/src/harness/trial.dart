import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:novel_contracts/novel_contracts.dart';

import '../model.dart';
import 'author_fixture.dart';
import 'harness.dart';
import 'ledger.dart';
import 'materials.dart';
import 'protocol.dart';
import 'skills.dart';

part 'trial_plan.dart';

// This seam replaces only the synthetic response. No key, client, URL, author
// store, prompt file or general-purpose request is accepted by the CLI.
typedef MockReply = Future<http.Response> Function(Json body);
final _jsonHeaders = {'content-type': 'application/json; charset=utf-8'};

Json _prompt(Json wire) {
  final content = (wire['messages'] as List).singleWhere(
    (v) => v['role'] == 'user',
  )['content'];
  return jsonDecode(
        content is String
            ? content
            : (content as List).map((v) => v['text']).join(),
      )
      as Json;
}

Future<http.Response> mockReply(Json wire) async {
  final prompt = _prompt(wire);
  final smoke = prompt.containsKey('authorInstruction');
  final answer = smoke
      ? {'title': '渡口', 'body': '林舟递过木牌。摆渡人验过还他，敲了三下船舷，他才登船。怀里的信仍然密封。'}
      : await authorFixture(prompt);
  return http.Response.bytes(
    utf8.encode(
      jsonEncode({
        'model': wire['model'],
        'usage': {
          'prompt_tokens': 400,
          'completion_tokens': 100,
          'total_tokens': 500,
          'prompt_cache_hit_tokens': 61,
          'prompt_cache_miss_tokens': 339,
          'completion_tokens_details': {
            'reasoning_tokens': wire['reasoning_effort'] == 'high' ? 40 : 0,
          },
        },
        'choices': [
          {
            'index': 0,
            'finish_reason': 'stop',
            'message': {
              'role': 'assistant',
              'content': jsonEncode(answer),
              'reasoning_content': 'H6_PRIVATE_CANARY',
            },
          },
        ],
      }),
    ),
    200,
    headers: _jsonHeaders,
  );
}

/// The final boundary runs only after the SDK and S2 wire validator. Record
/// exactly the JSON body (never headers), then reserve before handing it to
/// the simulator. A response is eligible for the model loop only after billing.
final class _Gate {
  _Gate(this.book, this.root, this.reply);
  final TrialJournal book;
  final String root;
  final MockReply reply;
  // Harness cancellation and Genkit timeout may precede a detached reply.
  // Once a root closes, no callback may reopen its pending reservation.
  bool closed = false;
  http.Response _reject() => http.Response('{}', 400, headers: _jsonHeaders);

  Future<http.Response> send(
    Json body,
    String attempt,
    Json binding,
    String previewWire,
  ) async {
    if (closed) return _reject();
    final p = book.plan;
    final role = binding['role']['role'];
    final params = binding['role']['parameters'];
    String? reserved;
    int? status;
    try {
      final messages = body['messages'] as List;
      final high = params['thinking'] == 'high';
      final expected = {
        'model': p['model'],
        'messages': messages,
        'max_tokens': p['outputPerCall'],
        'thinking': {'type': high ? 'enabled' : 'disabled'},
        if (high) 'reasoning_effort': 'high',
        'response_format': {'type': 'json_object'},
      };
      if (digest(body) != digest(expected) ||
          digest(messages) != previewWire ||
          params['timeoutMs'] != p['callMs'] ||
          params['model'] != p['model'] ||
          params['maxOutputTokens'] != p['outputPerCall']) {
        throw const Denied('wire');
      }
      final snapshot = {
        'body': body,
        'role': role,
        'binding': digest(binding),
        'plan': book.fingerprint,
        'bound': utf8.encode(jsonEncode(body)).length + 32 * messages.length,
      };
      book.reserve(root, attempt, snapshot);
      reserved = attempt;
      final remaining = book.remaining(root);
      if (remaining <= 0) throw const Denied('deadline');
      final response = await reply(
        jsonDecode(jsonEncode(body)) as Json,
      ).timeout(Duration(milliseconds: remaining.clamp(1, p['callMs'] as int)));
      if (closed) return _reject();
      status = response.statusCode;
      final raw = jsonDecode(utf8.decode(response.bodyBytes)) as Json;
      final choices = raw['choices'];
      final finish = choices is List && choices.length == 1
          ? choices.first['finish_reason']
          : null;
      final state = response.statusCode != 200
          ? 'http_${response.statusCode}'
          : raw['model'] != p['model']
          ? 'responseModel'
          : finish != 'stop'
          ? 'incomplete'
          : 'ok';
      book.settle(
        attempt,
        state,
        raw['model'] == p['model'] && raw['usage'] is Json
            ? raw['usage']
            : null,
        httpStatus: status,
        modelMatched: raw['model'] == p['model'],
        finish:
            const {
              'stop',
              'length',
              'content_filter',
              'tool_calls',
              'insufficient_system_resource',
            }.contains(finish)
            ? finish
            : 'unknown',
      );
      reserved = null;
      if (book.stopped != null) throw const Denied('stopped');
      return response;
    } on Object catch (e) {
      if (closed) return _reject();
      final reason = e is TimeoutException
          ? 'timeout'
          : e is Denied
          ? e.reason
          : 'transport';
      if (reserved != null) {
        book.settle(reserved, reason, null, httpStatus: status);
      } else {
        book.halt(reason);
      }
      // Non-retryable, scrubbed failure. The journal retains the actual reason.
      return _reject();
    }
  }
}

Future<Json> _smoke(_Gate gate, Json task) async {
  final preview = _writePreview(task['thinking']);
  final binding = _writeBinding(preview);
  String? before;
  final result = await OfflineDecisionModel.smoke(preview, task['question'], (
    role,
    messages,
  ) {
    before = digest(messages);
  }, (body) => gate.send(body, '${gate.root}/1', binding, before!));
  if (result.title.trim().isEmpty || result.body.trim().isEmpty) {
    throw const Denied('empty');
  }
  return {'kind': 'draft', 'title': result.title, 'text': result.body};
}

Future<Json> _session(
  _Gate gate,
  Json task,
  int deadline,
  int Function() now,
) async {
  final String root = gate.root;
  final String text = task['text'];
  final String? prior = task['prior'];
  final edit = task['edit'] == true;
  late RunLedger ledger;
  OfflineDecisionModel driver(String session, ModelRole role) {
    late OfflineDecisionModel model;
    model = _decision(role, (body) async {
      final run = session == root
          ? root
          : ledger.jobs.lastWhere((j) => j['session'] == session)['run'];
      final preflight = ledger.events.lastWhere(
        (e) => e['run'] == run && e['kind'] == 'reserve',
      )['data'];
      return gate.send(body, preflight['id'], model.binding, preflight['wire']);
    });
    return model;
  }

  final limits = gate.book.plan;
  var ref = 0;
  final h = Harness(
    id: root,
    goal: task['goal'],
    target: 1,
    permission: 1,
    workspace: 'synthetic-h6',
    revision: 1,
    selection: Selection(_work, 'door', 'v2', text, 0, text.length),
    room: ReadingRoom(_work, 2, [
      if (prior != null)
        Passage(
          work: _work,
          chapter: 1,
          version: 'v1',
          start: 0,
          end: prior.length,
          load: () => prior,
        ),
    ]),
    now: now,
    deadline: deadline,
    newReference: () => 'e${++ref}',
    canEdit: edit,
    skills: methods,
    allowed: [
      Tool.selection,
      Tool.read,
      Tool.search,
      Tool.skill,
      if (edit) Tool.diff,
    ],
    enabled: () => gate.book.stopped == null,
    model: driver(root, ModelRole.discussion),
    maxSteps: task['requests'],
    maxTools: limits['toolCap'],
  );
  ledger = RunLedger.create(
    scope: Delegation.scopeOf(h),
    now: now,
    limits: Limits(
      requests: task['requests'],
      tools: limits['toolCap'],
      childRequests: limits['perChild'],
      total: limits['childCap'],
      parallel: limits['childCap'],
      depth: limits['depth'],
      deadline: deadline,
      keepOutput: limits['outputPerCall'],
      keepInput: limits['inputPerCall'],
      keepTools: 0,
    ),
  );
  try {
    final team = Delegation(
      leader: h,
      ledger: ledger,
      driver: (session, role) => (script: null, model: driver(session, role)),
      allowed: task['delegate'],
      allowRetry: false,
      onDenied: gate.book.halt,
      protectPrivateReads: true,
    );
    final result = await h.start();
    await team.drained;
    final events = ledger.events;
    final kind = result['kind'];
    if (!['answer', 'replace', 'ask', 'wait', 'stop'].contains(kind) ||
        kind == 'replace' &&
            (!edit ||
                result['preview'] == text ||
                (result['text'] as String).trim().isEmpty)) {
      throw const Denied('invalidDecision');
    }
    return {
      'kind': kind,
      'text': result['text'],
      'refs': ?result['refs'],
      'uses': ?result['uses'],
      'actions': [
        for (final e in events)
          if (e['kind'] == 'tool') e['data']['name'],
      ],
      'children': ledger.jobs.length,
      'consumed': [
        for (final e in events)
          if (e['kind'] == 'consumed') e['run'],
      ],
      'reports': [
        for (final e in events)
          if (e['kind'] == 'report') e['data']['report']['kind'],
      ],
    };
  } finally {
    ledger.close();
  }
}

/// A fresh batch is the only write capability. Inspection cannot resume it.
Future<Json> rehearse(
  TrialBatch batch,
  RunFile file, {
  MockReply reply = mockReply,
  int Function()? elapsed,
}) async {
  final plan = trialPlan(batch);
  final watch = Stopwatch()..start();
  final now = elapsed ?? () => watch.elapsedMilliseconds;
  final book = TrialJournal.create(file, plan, now);
  try {
    for (final task in plan['tasks']) {
      if (book.stopped != null) break;
      final String root = task['id'];
      try {
        final deadline = book.begin(root);
        final gate = _Gate(book, root, reply);
        Json outcome;
        try {
          outcome = batch == TrialBatch.l0
              ? await _smoke(gate, task)
              : await _session(gate, task, deadline, now);
        } on Object {
          outcome = {'kind': 'failed'};
        } finally {
          gate.closed = true;
        }
        book.finish(root, outcome);
      } on Denied catch (e) {
        book.halt(e.reason);
      }
    }
    return book.report();
  } finally {
    book.close();
  }
}
