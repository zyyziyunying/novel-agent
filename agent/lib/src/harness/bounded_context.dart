// H7.2 synthetic runs only. No network, storage, timers or quota mutations.
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:novel_contracts/novel_contracts.dart';

import '../openai_responses.dart';
import 'context_wire.dart';
import 'harness.dart' show Decide;
import 'ledger.dart' show Denied;
import 'protocol.dart';

part 'context_fold.dart';

const projectionRule = 'closed-reads-1';

/// All fields are offline UTF-16 units. The host owns the ledger, including
/// concurrent reservations and the portion held back to finish the task.
final class InputBudget {
  InputBudget({
    required this.single,
    required this.window,
    required this.output,
    required this.margin,
    required this.remaining,
    required this.reserved,
    required this.finish,
  }) {
    for (final n in [
      single,
      window,
      output,
      margin,
      remaining,
      reserved,
      finish,
    ]) {
      integer(n);
    }
  }
  final int single, window, output, margin, remaining, reserved, finish;
  int get limit => max(
    0,
    min(single, min(window - output - margin, remaining - reserved - finish)),
  );
}

typedef ContextBinding = ({
  String run,
  String work,
  String branch,
  String revision,
  int target,
  int permission,
  String model,
  String methods,
  String rule,
  bool child,
});

/// A trusted host snapshot. Only [ContextEvent] instances derived from raw
/// host observations enter this list. No projected history can be fed back.
final class ContextFrame {
  ContextFrame({
    required this.binding,
    required Json task,
    required Iterable<ContextEvent> events,
    required Json remaining,
    required this.budget,
    Set<String> requiredRefs = const {},
  }) : _task = _clone(task),
       _remaining = _clone(remaining),
       _events = List.unmodifiable(events),
       _required = Set.unmodifiable(requiredRefs) {
    if (task.containsKey('history') ||
        task.containsKey('remaining') ||
        task['target'] != binding.target ||
        task['permission'] != binding.permission ||
        binding.rule != projectionRule ||
        binding.model != OpenAiWriter.sol.id ||
        binding.child && task.containsKey('collaboration')) {
      throw const Denied('invalidBinding');
    }
    final localRefs = <String>{};
    for (final (i, e) in _events.indexed) {
      if (e.sequence != i + 1 || e.binding != binding) {
        throw const Denied('eventConflict');
      }
      for (final ref in e._refs) {
        if (!localRefs.add(ref)) throw const Denied('invalidCitation');
      }
    }
  }
  final ContextBinding binding;
  final InputBudget budget;
  final Json _task, _remaining;
  final List<ContextEvent> _events;
  final Set<String> _required;

  bool _extends(ContextFrame old) {
    if (binding != old.binding ||
        jsonEncode(_task) != jsonEncode(old._task) ||
        _events.length < old._events.length) {
      return false;
    }
    for (final (i, e) in old._events.indexed) {
      if (_events[i].hash != e.hash) return false;
    }
    return true;
  }

  Json _view(List<Json> history) => {
    ..._task,
    'history': history,
    'remaining': _remaining,
  };
}

enum ContextPhase { freeze, publish, send, receive, deliver }

typedef ReadFrame = ContextFrame Function(ContextPhase phase);
typedef VerifyPin = bool Function(String ref, Json source);

Json _clone(Json value) => jsonDecode(jsonEncode(value)) as Json;

/// One instance per run. An invalidation is final. A new grant requires a
/// fresh instance with a newly authorized event set, never an old segment.
final class BoundedContext {
  BoundedContext({
    this.policy = Breakpoints.spaced,
    this.compress = true,
    this.onMeasure,
  });
  final Breakpoints policy;
  final bool compress;
  final void Function(Json row)? onMeasure;
  int _epoch = 0, _segment = 0;
  bool _closed = false;
  ContextFrame? _prior;
  List<_Range> _ranges = [];
  List<int> _previous = [], _stable = [], _head = [];

  void invalidate() {
    _closed = true;
    _epoch++;
    _prior = null;
    _ranges = [];
    _previous = [];
    _stable = [];
    _head = [];
  }

  void _active(int ticket) {
    if (_closed || ticket != _epoch) throw const Denied('staleProjection');
  }

  /// Host reads are synchronous. A legal append during preparation is
  /// included once at publication. A later append invalidates this answer.
  Future<Json> decide({
    required ReadFrame read,
    required Decide script,
    required VerifyPin verify,
    bool Function(Object?)? permits,
  }) async {
    if (_closed) throw const Denied('staleProjection');
    final ticket = ++_epoch;
    try {
      final start = read(ContextPhase.freeze);
      _active(ticket);
      if (_prior != null && !start._extends(_prior!)) {
        throw const Denied('historyConflict');
      }
      final watch = Stopwatch()..start();
      var plan = _plan(start, _ranges);
      final latest = read(ContextPhase.publish);
      _active(ticket);
      if (!latest._extends(start)) throw const Denied('historyConflict');
      // Always size the final tail, even when the event cursor did not move.
      final appended = latest._events.length - start._events.length;
      if (appended > 0 ||
          latest.budget.limit != start.budget.limit ||
          jsonEncode(latest._remaining) != jsonEncode(start._remaining) ||
          !_sameRefs(start._required, latest._required)) {
        plan = _plan(latest, _ranges);
      }
      if (integer(latest._remaining['decisions']) == 0 ||
          integer(latest._remaining['time']) == 0) {
        throw const Denied('exhausted');
      }
      final view = plan.view, wire = plan.wire;
      final replaced = !_sameRanges(_ranges, plan.ranges);
      final segment = _segment + (replaced ? 1 : 0);
      final child = latest.binding.child;
      final hard = latest.budget.limit;
      final size = wire.units;
      final bytes = wire.bytes;
      watch.stop();
      final common = sharedBytes(_previous, bytes);
      final head = wire.prefix(taskOnly: true);
      if (sharedBytes(head, wire.bytes) != head.length ||
          _prior != null &&
              (common < _head.length || !replaced && common < _stable.length)) {
        throw const Denied('prefixConflict');
      }
      final stopped = size > hard;
      if (!stopped) {
        wire.verify(view, policy, child: child);
        if (permits?.call(wire.generation) == false) {
          throw const Denied('visibility');
        }
      }
      final pins = _pins(view['history']);
      void checkEvidence(Iterable<String> refs) {
        for (final ref in refs) {
          final source = pins[ref];
          if (source == null || !verify(ref, _clone(source))) {
            throw const Denied('evidenceGap');
          }
        }
      }

      checkEvidence(latest._required);
      final row = <String, dynamic>{
        'cursor': latest._events.length,
        'appended': appended,
        'segment': segment,
        'limit': hard,
        'attempted': plan.attempted,
        'replaced': replaced,
        'before': plan.before,
        'beforeBytes': plan.beforeBytes,
        'units': size,
        'bytes': wire.bytes.length,
        'targetMet': size * 5 <= hard * 3,
        'stopped': stopped,
        'commonBytes': common,
        'taskBytes': head.length,
        'priorStableBytes': _stable.length,
        'marks': wire.marks,
        'ranges': [
          for (final r in plan.ranges) [r.first, r.last],
        ],
        'requiredCount': latest._required.length,
        'lostRefs': latest._required.difference(pins.keys.toSet()).toList(),
        'wireSha256': sha256.convert(wire.bytes).toString(),
        'unmarkedSha256': sha256
            .convert(utf8.encode(jsonEncode(generationBody(wire.plain, 2048))))
            .toString(),
        'markedBytes': wire.marks.isEmpty
            ? 0
            : wire.prefix(through: wire.marks.last).length,
        'buildUs': watch.elapsedMicroseconds,
        'rule': projectionRule,
      };
      onMeasure?.call(_clone(row));
      _active(ticket);
      if (stopped) throw const Denied('inputLimit');
      // Host hooks (including source revalidation) may have revoked access.
      final sending = read(ContextPhase.send);
      _active(ticket);
      if (!sending._extends(latest) ||
          sending._events.length != latest._events.length ||
          !_sameRefs(sending._required, latest._required) ||
          jsonEncode(sending._remaining) != jsonEncode(latest._remaining) ||
          size > sending.budget.limit) {
        throw const Denied('staleProjection');
      }
      _prior = latest;
      _segment = segment;
      _ranges = plan.ranges;
      _previous = wire.bytes;
      _stable = wire.prefix();
      _head = head;
      final result = _clone(await script(_clone(view)));
      void guard(ContextPhase phase) {
        _active(ticket);
        final live = read(phase);
        _active(ticket);
        if (!live._extends(latest) ||
            live._events.length != latest._events.length ||
            !_sameRefs(live._required, latest._required)) {
          throw const Denied('staleProjection');
        }
        if (permits?.call(result) == false) throw const Denied('visibility');
      }

      guard(ContextPhase.receive);
      final decision = Decision.parse(result);
      final citations = <String>{
        ...latest._required,
        ...List<String>.from(result['refs'] ?? []),
        ...List<String>.from(result['counterRefs'] ?? []),
      };
      final reports = {
        for (final e in view['history'])
          if (e['observation']?['report'] != null) e['observation']['run'],
      };
      for (final use in result['uses'] ?? []) {
        if (!reports.contains(use['run'])) throw const Denied('invalidReport');
      }
      checkEvidence(citations);
      guard(ContextPhase.deliver);
      checkEvidence(citations);
      _active(ticket);
      return decision.data;
    } catch (_) {
      // A late response must not invalidate a more recent turn.
      if (_epoch == ticket) invalidate();
      rethrow;
    }
  }

  _Plan _plan(ContextFrame frame, List<_Range> previous) {
    final hard = frame.budget.limit;
    _Plan encode(List<_Range> ranges, _Plan? initialPlan) {
      final view = frame._view(_project(frame, ranges));
      final wire = ContextWire.build(view, policy, child: frame.binding.child);
      return (
        view: view,
        wire: wire,
        ranges: ranges,
        before: initialPlan?.before ?? wire.units,
        beforeBytes: initialPlan?.beforeBytes ?? wire.bytes.length,
        attempted: initialPlan != null,
      );
    }

    // A newly required old citation must be restored from the original.
    final retained = previous.where((r) => !r.intersects(frame)).toList();
    var best = encode(retained, null);
    if (!compress || best.wire.units * 5 < hard * 4) return best;
    final initial = best.before;
    best = (
      view: best.view,
      wire: best.wire,
      ranges: retained,
      before: initial,
      beforeBytes: best.beforeBytes,
      attempted: true,
    );
    // Collapse contiguous repeated reads oldest first. Always rebuild from
    // originals. Stop adding ranges once the low watermark is reached.
    final ranges = <_Range>[];
    for (final range in _candidates(frame)) {
      ranges.add(range);
      final next = encode(List.of(ranges), best);
      if (next.wire.units < best.wire.units) best = next;
      if (best.wire.units * 5 <= hard * 3) break;
    }
    return best;
  }
}

typedef _Plan = ({
  Json view,
  ContextWire wire,
  List<_Range> ranges,
  int before,
  int beforeBytes,
  bool attempted,
});
bool _sameRefs(Set<String> a, Set<String> b) =>
    a.length == b.length && a.containsAll(b);
