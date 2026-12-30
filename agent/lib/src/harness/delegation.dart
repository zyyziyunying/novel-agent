part of 'harness.dart';

/// Factory sees only an opaque session and the host-selected parameter role.
/// It never receives the private prompt, actor handles or a writable store.
typedef ChildDriver = ({Decide? script, OfflineDecisionModel? model});
typedef DriverFactory = ChildDriver Function(String session, ModelRole role);

final class _Seat {
  _Seat(this.team, this.run, {this.draft = false, this.showSelection = true});
  final Delegation team;
  final String run;
  final bool draft, showSelection;
  String? blocked;
  bool get lead => run == team.ledger.parent;
  bool get canDelegate => lead && team.allowed;
  void guard() {
    if (blocked != null) throw _Halt(blocked!);
    if (!team.ledger.valid(run)) throw const _Halt('stale');
    if (lead && team._used.any((r) => !team._eligible(r))) {
      throw const _Halt('staleReport');
    }
  }

  void checkDelivery(ActionKind kind) {
    if (!lead && kind == ActionKind.replace && !draft) {
      throw const _Halt('denied');
    }
    if (lead && team._readers.length < team.requiredReaders) {
      throw const _Halt('missingIndependentReport');
    }
  }

  void tool(String id, String name) =>
      team.ledger.toolStep(run, 'tool/$run/$id', name);
  void reserve(String id, List messages, OfflineDecisionModel model) {
    final binding = model.binding;
    try {
      team.ledger.reserve(
        run,
        id,
        messages,
        binding['role']['parameters']['maxOutputTokens'],
        binding: binding,
      );
    } on Denied catch (e) {
      blocked = e.reason;
      rethrow;
    }
  }

  void settle(String id, Json usage) => team.ledger.settle(run, id, usage);
  void end() {
    if (!lead) return;
    team.ledger.closeRunning();
    for (final child in team._children.values) {
      if (child._state == _State.running) child.stop();
    }
  }

  void notify() {
    if (lead) team._wake();
  }

  void invalidate(String reason) {
    if (!lead) return;
    team.ledger.invalidate(reason);
    for (final child in team._children.values) {
      child.stop();
    }
    team._wake();
  }
}

/// Attach optional parent operations to one H1 loop. Children always use an
/// ordinary H1 loop with a separate history and no delegation capability.
final class Delegation {
  Delegation({
    required this.leader,
    required this.ledger,
    required this.driver,
    this.allowed = true,
    this.allowRetry = true,
    this.onDenied,
    this.allowDraft = false,
    this.requiredReaders = 0,
    this.protectPrivateReads = false,
    Iterable<Tool> transferable = Tool.values,
    Iterable<Method>? shareMethods,
  }) : _transferable = Set.unmodifiable(transferable),
       _methodPins = Set.unmodifiable(
         (shareMethods ?? methods).map((m) => digest(m.pin)),
       ) {
    if (leader.model != null && leader.model!.role != ModelRole.discussion ||
        leader._seat != null ||
        leader._state != _State.ready ||
        digest(scopeOf(leader)) != digest(ledger.scope)) {
      throw const Denied('ownership');
    }
    integer(requiredReaders);
    ledger.attach();
    leader._seat = _Seat(this, leader.id);
  }
  static Json scopeOf(Harness h) => {
    'workspace': h.workspace,
    'work': h.room.work,
    'root': h.id,
    'revision': h.revision,
    'target': h.target,
    'permission': h.permission,
    'candidate': digest(h.selection.visible),
    'goal': digest(h.goal),
    'policy': 'h2-v1',
  };
  static const _neutralTrial = {'question': '单独试写另一份选段。', 'stop': '只交一份'};
  static const _blind = '读到这里，你先注意到什么？哪些原句让你这样想？';
  static const _probe = '哪些原句会让你改变刚才的看法？请区分初读和追问后的判断。';
  final Harness leader;
  final RunLedger ledger;
  final DriverFactory driver;
  final bool allowed, allowDraft, protectPrivateReads, allowRetry;
  final int requiredReaders;
  final void Function(String)? onDenied;
  final Set<Tool> _transferable;
  final Set<String> _methodPins;
  final _children = <String, Harness>{};
  final _runs = <String, Future<void>>{};
  final _specs = <String, Json>{};
  final _used = <String>{}, _readers = <String>{};
  final _actions = <String, ({String fp, Future<Json> result})>{};
  Completer<void>? _waiting;

  /// Changed candidates always start from a new history, even with the
  /// same author goal and chapter revision.
  void changeCandidate(Selection selection) {
    if (selection.work != leader.room.work) throw const Denied('foreignTask');
    if (digest(selection.visible) != ledger.scope['candidate']) {
      leader._invalidate('candidateChanged');
    }
  }

  // Host-only audit views. Never project the parent's history into a child.
  List<Json> historyFor(String run) =>
      (run == leader.id ? leader : _child(run))._history.map(_copy).toList();

  List<Json> trace(String run) => _child(run).trace;
  Future<void> get drained => Future.wait(_runs.values);
  Json get catalog => {
    'kind': 'delegate',
    'modes': ['fresh', 'scoped'],
    'spawn': [
      'key',
      'mode',
      'question',
      'purpose',
      'deliverable',
      'until',
      'stop',
      'refs',
      'preset',
    ],
    'deliverables': ['observation', if (allowDraft) 'draft'],
    'presets': ['evidence-v1', null],
    'followup': ['key', 'run', 'question'],
    'blindFollowup': 'evidence',
    'send': ['key', 'run', 'ref'],
    for (final op in ['cancel', 'wait', if (allowRetry) 'retry'])
      op: ['key', 'run'],
    'requiredReaders': requiredReaders,
    if (protectPrivateReads && allowDraft) 'neutralTrial': _neutralTrial,
  };

  Harness _child(String run) =>
      _children[run] ?? (throw const Denied('foreignTask'));
  bool _eligible(String run) {
    final child = _child(run);
    return ledger.valid(run) &&
        child.room.current &&
        child.selectionCurrent?.call() != false;
  }

  void _wake() {
    final waiting = _waiting;
    if (waiting != null && !waiting.isCompleted) waiting.complete();
  }

  // Only local observations are transmittable. Never pass a sibling's
  // reasoning, history, or an unverified string supplied by the caller.
  Json _evidence(String ref, int cutoff) {
    for (final item in leader._history) {
      final result = item['observation'];
      if (item['decision']?['kind'] != 'tool' || result == null) continue;
      for (final hit in result['matches'] as List? ?? []) {
        if (hit['ref'] == ref &&
            hit['chapter'] <= cutoff &&
            hit['source'] == 'prose' &&
            leader.room.canForward(hit, cutoff)) {
          return _copy(hit);
        }
      }
    }
    throw const Denied('invalidEvidence');
  }

  Future<Json> _act(Json decision) {
    final args = decision['args'] as Json;
    final key = args['key'] as String;
    final fp = digest(decision);
    final prior = _actions[key];
    if (prior != null) {
      if (prior.fp != fp) throw const Denied('conflict');
      return prior.result.then(_copy);
    }
    final result = _apply(decision['name'], args, key);
    _actions[key] = (fp: fp, result: result);
    return result.then(_copy);
  }

  Future<Json> _apply(String op, Json args, String key) async {
    try {
      // Free text can carry an unshared quote even with an empty refs list.
      // After a private read, allow blind projections or the neutral trial
      // request only. No model-written question or stop text crosses the seam.
      if (protectPrivateReads && (op == 'spawn' || op == 'followup')) {
        final fresh = op == 'spawn'
            ? args['mode'] == 'fresh'
            : _specs[args['run']]?['mode'] == 'fresh';
        final trial =
            op == 'spawn' &&
            args['deliverable'] == 'draft' &&
            _neutralTrial.entries.every((e) => args[e.key] == e.value);
        if (!fresh && !trial) {
          final cutoff = op == 'spawn'
              ? args['until']
              : _specs[args['run']]?['until'];
          for (final item in leader._history) {
            for (final hit in item['observation']?['matches'] ?? []) {
              if (cutoff == null ||
                  hit["source"] != "prose" ||
                  !leader.room.canForward(hit, cutoff)) {
                throw const Denied('privateMaterial');
              }
            }
          }
        }
      }
      if (op == 'spawn') return _spawn(args, key);
      final run = args['run'] as String;
      final child = _child(run);
      final spec = _specs[run]!;
      switch (op) {
        case 'wait':
          return await _wait(run, key);
        case 'cancel':
          final reply = ledger.cancel(leader.id, key, run);
          for (final other in _children.values.where((h) => h.id == child.id)) {
            other.stop();
          }
          return reply;
        case 'send':
          if (spec['mode'] == 'fresh') throw const Denied('blind');
          if (!spec['tools'].contains('read') &&
              !spec['tools'].contains('search')) {
            throw const Denied('scope');
          }
          final material = _evidence(args['ref'], spec['until']);
          final receipt = ledger.send(leader.id, key, run, material);
          child._pending.add({'material': material});
          return receipt;
        case 'followup':
          if (!_eligible(run) ||
              child._invalid != null ||
              child._state == _State.failed ||
              !child._events.any(
                (e) => {
                  'ask',
                  'answer',
                  'replace',
                  'report',
                }.contains(e['result']?['kind']),
              )) {
            throw const Denied('incompatible');
          }
          final blind = spec['mode'] == 'fresh';
          if (blind && args['question'] != 'evidence') {
            throw const Denied('blind');
          }
          return _launch(key, {
            ...spec,
            'question': blind ? _probe : args['question'],
            'prompted': true,
          }, previous: run);
        case 'retry':
          if (!allowRetry) throw const Denied('retryDisabled');
          if (!_eligible(run) ||
              child._state != _State.failed ||
              child._frozen == null) {
            throw const Denied('notRetryable');
          }
          return _launch(key, spec, previous: run, retry: true);
        default:
          throw const Denied('denied');
      }
    } on Denied catch (e) {
      onDenied?.call(e.reason);
      return {'gap': e.reason};
    }
  }

  Json _spawn(Json a, String key) {
    final mode = a['mode'], until = a['until'] as int;
    final blind = mode == 'fresh';
    final draft = a['deliverable'] == 'draft';
    if (!{'fresh', 'scoped'}.contains(mode) ||
        !{'observation', 'draft'}.contains(a['deliverable']) ||
        draft && (!allowDraft || blind || until != leader.room.until) ||
        until > leader.room.until ||
        !{null, 'evidence-v1'}.contains(a['preset']) ||
        blind && (a['preset'] != null || until != leader.room.until)) {
      throw const Denied('scope');
    }
    final evidence = [for (final ref in a['refs']) _evidence(ref, until)];
    final tools = leader._tools.intersection(_transferable);
    if (until < leader.room.until) tools.removeAll({Tool.selection, Tool.diff});
    if (blind || a['preset'] != null) {
      tools.retainAll({Tool.selection, Tool.search, Tool.read});
    }
    if (!tools.contains(Tool.read) &&
        !tools.contains(Tool.search) &&
        evidence.isNotEmpty) {
      throw const Denied('scope');
    }
    final grant = {
      'mode': mode,
      'until': until,
      'tools': tools.map((t) => t.name).toList(),
      'methods': blind ? [] : (_methodPins.toList()..sort()),
      'preset': a['preset'],
      'draft': draft,
      'candidate': ledger.scope['candidate'],
      'scope': digest(ledger.scope),
    };
    final deadline = ledger.deadline < leader.deadline
        ? ledger.deadline
        : leader.deadline;
    return _launch(key, {
      ...a,
      'grant': digest(grant),
      'tools': grant['tools'],
      'evidence': evidence,
      if (blind) 'readerSources': leader.room.readerSources,
      'deadline': deadline,
      'role': blind
          ? 'style'
          : draft
          ? 'edit'
          : 'continuity',
      'candidate': ledger.scope['candidate'],
    });
  }

  Json _launch(String key, Json spec, {String? previous, bool retry = false}) {
    final reply = ledger.accept(
      leader.id,
      key,
      spec,
      previous: previous,
      retry: retry,
    );
    final run = reply['run'] as String;
    if (_runs.containsKey(run) || !ledger.claim(run)) return reply;
    _specs[run] = spec;
    final blind = spec['mode'] == 'fresh';
    final old = previous == null ? null : _child(previous);
    final role = ModelRole.parse(spec['role']);
    final session = reply['session'] as String;
    final selected = leader.selection;
    final text = selected.visible['text'] as String;
    final room = leader.room.restrict(spec['until'], fresh: blind);
    final policy = driver(session, role);
    if ((policy.model == null) == (policy.script == null) ||
        policy.model != null &&
            (policy.model!.workId != room.work || policy.model!.role != role) ||
        old != null &&
            digest(old.model?.binding ?? {}) !=
                digest(policy.model?.binding ?? {})) {
      ledger.finish(run, null);
      throw const Denied('role');
    }
    var ref = old?._refs.length ?? 0;
    final child = Harness(
      id: session,
      workspace: leader.workspace,
      revision: leader.revision,
      goal: blind ? _blind : spec['question'],
      target: blind ? 1 : leader.target,
      permission: blind ? 1 : leader.permission,
      selection: blind
          ? Selection(room.work, 'excerpt', 'visible', text, 0, text.length)
          : selected,
      room: room,
      allowed: items(spec['tools'], (s) => Tool.values.byName(readText(s))),
      skills: blind
          ? const []
          : leader._skills.where((m) => _methodPins.contains(digest(m.pin))),
      now: leader.now,
      deadline: spec['deadline'],
      enabled: leader.enabled,
      selectionCurrent: leader.selectionCurrent,
      permits: leader.permits,
      canEdit: leader.canEdit == null ? null : spec['deliverable'] == 'draft',
      decide: policy.script,
      model: policy.model,
      newReference: () => 'e${++ref}',
    );
    child._seat = _Seat(
      this,
      run,
      draft: spec['deliverable'] == 'draft',
      showSelection: room.until == leader.room.until,
    );
    if (old != null) {
      child._history.addAll(old._history.map(_copy));
      child._refs.addAll(old._refs);
      child._used.addAll(old._used);
      child._queries.addAll(old._queries);
      child._turn = old._turn;
      if (retry) {
        child._state = _State.failed;
        child._action = old._action;
        child._attempt = old._attempt;
        child._frozen = old._frozen;
        child._wire = old._wire;
        child._steps = old._steps;
        child._calls = old._calls;
      } else {
        child._history.addAll(old._pending.map(_copy));
        child._history.add({
          'previousGoal': old.goal,
          'priorReport': _report(old._events.last['result'], old),
        });
        child._history.add({'followup': spec['question']});
      }
    } else if (!blind) {
      child._history.add({
        'deliverable': spec['deliverable'],
        'stop': spec['stop'],
        'material': spec['evidence'],
        if (spec['preset'] != null) 'method': '区分亲见、转述和猜测，只引用已读原文。',
      });
    }
    _children[run] = child;
    ledger.progress(run, {'state': 'active', 'binding': ?child.model?.binding});
    _runs[run] = _work(run, child, retry, key);
    return reply;
  }

  Json? _report(Json result, Harness child) {
    final kind = switch (result['kind']) {
      'answer' || 'report' => 'observation',
      'replace' => 'candidate',
      'ask' => 'question',
      _ => null,
    };
    if (kind == null) return null;
    final refs = result['refs'] as List? ?? [];
    final counter = result['counterRefs'] as List? ?? [];
    final pins = <Json>[], opposing = <Json>[], coverage = <Json>[];
    for (final item in child._history) {
      final observation = item['observation'];
      if (observation == null) continue;
      if (refs.contains(observation['ref'])) pins.add(observation);
      if (counter.contains(observation['ref'])) opposing.add(observation);
      if (observation['scanned'] != null) {
        coverage.add({
          'ranges': observation['scanned'],
          'truncated': observation['truncated'],
        });
      }
      for (final m in observation['matches'] as List? ?? []) {
        if (refs.contains(m['ref'])) pins.add(m as Json);
        if (counter.contains(m['ref'])) opposing.add(m as Json);
      }
    }
    return {
      'kind': kind,
      'text': result['text'],
      'evidence': pins,
      'counterEvidence': opposing,
      'coverage': coverage,
      if (kind == 'candidate')
        'candidateId': digest([child._seat!.run, result['text']]),
      'gaps': [
        ...?result['gaps'] as List?,
        for (final item in child._history)
          if (item['observation']?['gap'] != null) item['observation']['gap'],
      ],
    };
  }

  Future<void> _work(String run, Harness child, bool retry, String key) async {
    Json? report;
    try {
      final result = await (retry ? child.retry(key) : child.start(key: key));
      if (result['kind'] == 'stopped' && ledger.valid(run)) {
        onDenied?.call(result['reason'] ?? 'invalidChild');
      }
      report = _report(result, child);
    } on Exception {
      onDenied?.call('childFailure');
      // Report failure without disclosing provider or loader details.
      report = null;
    } finally {
      ledger.finish(run, report);
    }
  }

  Future<Json> _wait(String run, String key) async {
    final child = _child(run);
    ledger.waitFor(leader.id, key, run);
    final signal = _waiting = Completer<void>();
    try {
      await Future.any([
        _runs[run]!,
        signal.future,
      ]).timeout(Duration(milliseconds: child.deadline - leader.now()));
    } on TimeoutException {
      throw const _Halt('deadline');
    } finally {
      _waiting = null;
    }
    leader._guard();
    if (signal.isCompleted) return {'gap': 'interrupted'};
    ledger.receive(leader.id, run);
    ledger.ack(leader.id, run);
    if (!_eligible(run)) return {'gap': 'stale'};
    final report = ledger.consume(leader.id, run);
    if (report == null) return {'gap': 'consumed'};
    if (report['kind'] == 'missing') return {'gap': 'missing', 'run': run};
    final spec = _specs[run]!;
    _used.add(run);
    if (spec['mode'] == 'fresh' &&
        spec['prompted'] != true &&
        report['kind'] == 'observation' &&
        (report['evidence'] as List).isNotEmpty) {
      _readers.add(child.id);
    }
    if (spec['mode'] == 'fresh') {
      for (final pin in [
        ...report['evidence'] as List,
        ...report['counterEvidence'] as List,
        for (final scanned in report['coverage']) ...scanned['ranges'] as List,
      ]) {
        if (pin['version'] == 'visible') {
          pin.addAll(leader.selection.visible);
        } else {
          final source = spec['readerSources'][pin['version']];
          if (source == null) throw const _Halt('invalidCitation');
          pin.addAll(source);
        }
      }
    }
    for (final pin in [
      ...report['evidence'] as List,
      ...report['counterEvidence'] as List,
    ]) {
      pin['ref'] = "$run/${pin['ref']}";
      leader._refs.add(pin['ref']);
    }
    return {
      'run': run,
      'candidate': spec['candidate'],
      'prompted': spec['prompted'] == true,
      'report': report,
    };
  }
}
