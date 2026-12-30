import 'dart:async';
import 'dart:convert';

import 'package:novel_contracts/novel_contracts.dart';

import '../model.dart' show DeepSeekFailure, OfflineDecisionModel;
import 'ledger.dart';
import 'materials.dart';
import 'protocol.dart';
import 'skills.dart';

part 'delegation.dart';

typedef Decide = Future<Json> Function(Json input);
Json _copy(Json value) => jsonDecode(jsonEncode(value)) as Json;

enum _State { ready, running, waiting, failed, ended }

/// One in-memory author goal on a synthetic, immutable work. No repository
/// access. All control changes synchronously invalidate the old capability.
final class Harness {
  Harness({
    required this.id,
    required this.goal,
    required this.target,
    required this.permission,
    required this.selection,
    required this.room,
    required this.now,
    required this.deadline,
    required this.newReference,
    required this.workspace,
    required this.revision,
    this.decide,
    this.model,
    this.maxSteps = 8,
    this.maxTools = 4,
    this.onEvent,
    this.namedSkill,
    this.enabled,
    this.selectionCurrent,
    this.permits,
    this.canEdit,
    Iterable<Tool> allowed = Tool.values,
    Iterable<Method> skills = const [],
  }) : _tools = Set.unmodifiable(allowed),
       _skills = List.unmodifiable(skills.where((m) => m.view == 'author')) {
    if (selection.work != room.work ||
        (decide == null) == (model == null) ||
        model != null && model!.workId != room.work ||
        _skills.map((v) => v.id).toSet().length != _skills.length) {
      throw const FormatException('决策器、作品或方法目录冲突');
    }
    readText(goal);
    readText(id);
    readText(workspace);
    integer(target);
    integer(permission);
    integer(revision);
    integer(maxSteps);
    integer(maxTools);
  }

  final String workspace, id, goal;
  final int target, permission, deadline, maxSteps, maxTools, revision;
  final Selection selection;
  final ReadingRoom room;
  final bool Function(Object? value)? permits;
  final bool? canEdit;
  final Decide? decide;
  final OfflineDecisionModel? model;
  final int Function() now;
  final String Function() newReference;
  final String? namedSkill;
  final bool Function()? enabled, selectionCurrent;
  final void Function(String)? onEvent;
  final Set<Tool> _tools;
  final List<Method> _skills;

  _Seat? _seat;
  final _events = <Json>[], _history = <Json>[], _pending = <Json>[];
  final _queries = <String>{}, _refs = <String>{};
  final _used = <Passage>{};
  Completer<Decision>? _interrupt;
  final _requests = <String, ({String fingerprint, Future<Json> result})>{};
  var _state = _State.ready;
  int _turn = 0, _action = 0, _steps = 0, _attempt = 0, _calls = 0;
  String? _invalid, _wire;
  Json? _frozen;
  List<Json> get trace => _events.map(_copy).toList();

  void _record(String kind, [Json data = const {}]) {
    _events.add(
      _copy({
        'event': _events.length + 1,
        'workspace': workspace,
        'work': room.work,
        'revision': revision,
        'root': _seat?.team.ledger.parent ?? id,
        'session': id,
        'target': target,
        'permission': permission,
        'turn': _turn,
        'action': _action,
        'attempt': _attempt,
        'kind': kind,
        ...data,
      }),
    );
    onEvent?.call(kind);
  }

  void stop() => _invalidate('cancelled');
  void correct(int revision) {
    if (revision > target) _invalidate('targetChanged', revision);
  }

  void revoke(int revision) {
    if (revision > permission) _invalidate('revoked', revision);
  }

  void _invalidate(String reason, [int? version]) {
    if (_invalid != null) return;
    _invalid = reason;
    _seat?.invalidate(reason);
    final signal = _interrupt;
    if (signal != null && !signal.isCompleted) {
      signal.completeError(_Halt(reason));
    }
    _record('invalidated', {'reason': reason, 'version': ?version});
  }

  void _guard() {
    if (_invalid != null) throw _Halt(_invalid!);
    _seat?.guard();
    if (now() >= deadline) throw const _Halt('deadline');
    if (enabled?.call() == false) throw const _Halt('disabled');
    if (selectionCurrent?.call() == false ||
        _used.any((g) => g.current?.call() == false)) {
      throw const _Halt('sourceChanged');
    }
  }

  Future<Json> start({String key = 'start'}) => _accept(key, 'start');
  Future<Json> supplement(String key, String text) =>
      _accept(key, 'send', readText(text));
  Future<Json> wake(String key, String text) =>
      _accept(key, 'wake', readText(text));
  Future<Json> retry(String key) => _accept(key, 'retry');

  /// Claim before running. A concurrent duplicate waits on the same receipt.
  /// Copies prevent a caller from rewriting the retained receipt or history.
  Future<Json> _accept(String key, String op, [String? message]) {
    readText(key);
    final fingerprint = digest([op, message]);
    final prior = _requests[key];
    if (prior != null) {
      if (prior.fingerprint != fingerprint) {
        throw const FormatException('同号不同内容');
      }
      return prior.result.then((value) {
        final copy = _copy(value);
        if (copy.containsKey('id')) {
          try {
            _guard();
          } on _Halt catch (e) {
            return {'kind': 'historical', 'reason': e.reason, 'receipt': copy};
          }
        }
        return copy;
      });
    }
    if (_invalid != null) {
      return Future.value({'kind': 'stopped', 'reason': _invalid});
    }
    if (op == 'send') {
      if (_state == _State.ended || _state == _State.failed) {
        throw StateError('会话已结束或待重试');
      }
      _pending.add({'author': message});
      _seat?.notify();
      final receipt = Future<Json>.value({
        'kind': 'received',
        'active': _state == _State.running,
      });
      _requests[key] = (fingerprint: fingerprint, result: receipt);
      _record('supplement', {'key': key});
      return receipt.then(_copy);
    }
    final requiredState = switch (op) {
      'start' => _State.ready,
      'retry' => _State.failed,
      _ => _State.waiting,
    };
    if (_state != requiredState) throw StateError('会话不接受该操作');
    _state = _State.running;
    if (message != null) _pending.add({'author': message});
    if (op != 'retry') _turn++;
    final receipt = Future.microtask(() => _drive(op));
    _requests[key] = (fingerprint: fingerprint, result: receipt);
    _record('accepted', {'key': key, 'op': op, 'fingerprint': fingerprint});
    return receipt.then(_copy);
  }

  Json _project() {
    _history.addAll(_pending);
    _pending.clear();
    return _copy({
      'goal': goal,
      'canEdit': ?canEdit,
      if (_seat?.canDelegate == true) 'collaboration': _seat!.team.catalog,
      'target': target,
      'permission': permission,
      'policy': 'h1-v1',
      if (_seat?.showSelection != false) 'selection': selection.visible,
      'until': room.until,
      'observer': ?room.observer,
      'tools': [
        for (final t in Tool.values)
          if (_tools.contains(t)) t.description,
      ],
      if (_tools.contains(Tool.read)) 'catalog': room.catalog,
      if (_tools.contains(Tool.skill))
        'skills': [for (final s in _skills) s.describe(_tools)],
      'history': _history,
      'remaining': {
        'tools': maxTools - _calls,
        'decisions': maxSteps - _steps,
        'readUnitsPerQuery': room.limit,
        'time': deadline - now(),
      },
    });
  }

  /// Bind the action once. Only an explicit retry can reuse this input.
  Future<Decision> _next(bool retry) async {
    _guard();
    if (_steps >= maxSteps) throw const _Halt('decisionLimit');
    if (!retry) {
      _action++;
      _attempt = 0;
      _wire = null;
      _frozen = _project();
    }
    final input = _frozen!;
    if (permits?.call(input) == false) throw const _Halt('visibility');
    if (jsonEncode(input).length > 32000) throw const _Halt('inputLimit');
    _attempt++;
    _steps++;
    _record('decide', {
      'input': input,
      'digest': digest(input),
      'binding': ?model?.binding,
    });
    _guard();
    final signal = Completer<Decision>();
    _interrupt = signal;
    // Control events complete the host call immediately. The detached
    // transport may still settle its own usage but cannot drive the loop.
    final timer = Timer(
      Duration(milliseconds: deadline - now()),
      () => _invalidate('deadline'),
    );
    try {
      return await Future.any([signal.future, _dispatch(input)]);
    } finally {
      timer.cancel();
      _interrupt = null;
    }
  }

  Future<Decision> _dispatch(Json input) async {
    if (model == null) {
      return Decision.parse(_copy(await decide!(_copy(input))));
    }
    final charge = '${_seat?.run}/$_turn/$_action/$_attempt';
    return model!.decide(
      input,
      (messages) {
        if (permits?.call(messages) == false) throw const _Halt('visibility');
        final wire = digest(messages);
        if (_wire != null && _wire != wire) {
          throw const FormatException('重试输入改变');
        }
        _wire = wire;
        _record('beforeSend', {'digest': wire});
        _guard();
        _seat?.reserve(charge, messages, model!);
      },
      (usage) {
        _record('usage', {'usage': usage});
        if (usage['attempt']['sent'] == true) _seat?.settle(charge, usage);
      },
    );
  }

  String _reference() {
    final value = readText(newReference());
    if (!_refs.add(value)) throw const FormatException('重复的证据编号');
    return value;
  }

  Json _method(Json args) {
    final entry = _skills
        .where((s) => digest(s.pin) == digest(args))
        .firstOrNull;
    if (entry == null) throw const _Halt('skillUnavailable');
    final text = entry.read();
    if (text == null || text.length > 4096 || digest(text) != entry.checksum) {
      throw const _Halt('skillChanged');
    }
    return {...entry.pin, 'method': text};
  }

  Json _execute(Tool tool, Json args) {
    switch (tool) {
      case Tool.read || Tool.search || Tool.knowledge:
        return room.query(tool, args, _reference, (g) {
          _used.add(g);
          _guard();
        });
      case Tool.selection:
        return {...selection.visible, 'ref': _reference()};
      case Tool.skill:
        return _method(args);
      case Tool.diff:
        final before = selection.visible['text'] as String;
        final replacement = args['replacement'] as String;
        final diff = TextChange.between(before, replacement);
        return {
          'start': selection.start + diff.start,
          'end': selection.start + diff.end,
          'version': selection.version,
          'replacement': diff.replacement,
        };
    }
  }

  void _invoke(Decision decision) {
    final tool = decision.tool!;
    if (!_tools.contains(tool)) throw const _Halt('denied');
    if (!_queries.add(digest(decision.data))) throw const _Halt('noProgress');
    if (_calls >= maxTools) throw const _Halt('toolLimit');
    _record('request', {'purpose': tool.name, 'decision': decision.data});
    _guard();
    _seat?.tool('$_turn/$_action', tool.name);
    _calls++;
    final observation = _execute(tool, decision.data['args']);
    final item = {'decision': decision.data, 'observation': observation};
    _record('observed', item);
    _guard();
    _history.add(item);
  }

  Future<Json> _drive(String op) async {
    try {
      _guard();
      if (op == 'start' && namedSkill != null) {
        if (!_tools.contains(Tool.skill)) throw const _Halt('denied');
        final method = _skills.where((s) => s.id == namedSkill).firstOrNull;
        if (method == null) throw const _Halt('skillUnavailable');
        _action++;
        _invoke(
          Decision.parse({'kind': 'tool', 'name': 'skill', 'args': method.pin}),
        );
      }
      var retry = op == 'retry';
      while (true) {
        final decision = await _next(retry);
        retry = false;
        _guard();
        if (_pending.isNotEmpty) continue;
        if (permits?.call(decision.data) == false) {
          throw const _Halt('visibility');
        }
        if (canEdit == false && decision.kind == ActionKind.replace) {
          throw const _Halt('denied');
        }
        if (decision.kind == ActionKind.delegate) {
          final seat = _seat;
          if (seat == null || !seat.canDelegate) throw const _Halt('denied');
          if (!seat.team._actions.containsKey(decision.data['args']['key'])) {
            if (_calls >= maxTools) throw const _Halt('toolLimit');
            _calls++;
            seat.tool('$_turn/$_action', decision.data['name']);
          }
          _record('request', {'decision': decision.data});
          _guard();
          final response = await seat.team._act(decision.data);
          _guard();
          final item = {'decision': decision.data, 'observation': response};
          _record('observed', item);
          _history.add(item);
          continue;
        }
        if (decision.tool != null) {
          _invoke(decision);
          continue;
        }
        final data = decision.data;
        if (decision.kind == ActionKind.report &&
            (_seat?.lead != false ||
                !(data['counterRefs'] as List).every(_refs.contains))) {
          throw const _Halt('invalidReport');
        }
        if (data['refs'] case final List refs) {
          if (!refs.every(_refs.contains)) throw const _Halt('invalidCitation');
        }
        if (data['uses'] case final List uses) {
          final consumed = {
            for (final x in _history)
              if (x['observation']?['report'] != null) x['observation']['run'],
          };
          if (_seat?.lead != true ||
              !uses.every((u) => consumed.contains(u['run']))) {
            throw const _Halt('invalidReport');
          }
        }
        final waiting =
            decision.kind == ActionKind.ask || decision.kind == ActionKind.wait;
        if (!waiting) _seat?.checkDelivery(decision.kind);
        final result = {
          ...data,
          if (decision.kind == ActionKind.replace)
            'preview': selection.replace(data['text']),
          'id': '$id/$_turn/$_action',
          'target': target,
          'permission': permission,
          'sources': _refs.toList(),
          'workspace': workspace,
          'work': room.work,
          'revision': revision,
          'inputDigest': digest(_frozen!),
          'baseline': digest(selection.visible),
          'selection': selection.visible,
        };
        _record('review');
        _guard();
        if (_pending.isNotEmpty) continue;
        _state = waiting ? _State.waiting : _State.ended;
        if (!waiting) _seat?.end();
        if (waiting) _history.add({'decision': data});
        _record(waiting ? 'waiting' : 'end', {'result': result});
        return result;
      }
    } on _Halt catch (e) {
      return _end(e.reason);
    } on Denied catch (e) {
      return _end(e.reason);
    } on DeepSeekFailure catch (e) {
      final status = e.usage['attempt']['status'];
      final retryable =
          _steps < maxSteps &&
          _pending.isEmpty &&
          {'timeout', 'transport', 'http_429', 'http_503'}.contains(status);
      return _end('modelFailure', retryable: retryable);
    } on FormatException {
      return _end('invalid');
    } on Exception {
      return _end('unavailable');
    }
  }

  Json _end(String reason, {bool retryable = false}) {
    try {
      _guard();
    } on _Halt catch (e) {
      reason = e.reason;
      retryable = false;
    }
    _state = retryable ? _State.failed : _State.ended;
    if (!retryable) _seat?.end();
    _record('end', {
      'reason': reason,
      'retryable': retryable,
      'sources': _refs.toList(),
    });
    return {'kind': 'stopped', 'reason': reason, 'retryable': retryable};
  }
}

final class _Halt implements Exception {
  const _Halt(this.reason);
  final String reason;
}
