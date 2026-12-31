// H8.2: local, opt-in host for a single authorized run. No transport or store.
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:novel_contracts/novel_contracts.dart';

import '../openai_responses.dart' show OpenAiWriter;
import 'bounded_context.dart' show ContextBinding, ContextEvent, InputBudget;
import 'context_wire.dart';
import 'harness.dart' show Decide;
import 'ledger.dart' show Denied;
import 'protocol.dart';

part 'evidence_projection.dart';

const evidenceRule = 'evidence-2';

enum EvidenceHold { author, citation, conflict, investigation, reread }

enum RereadLimit {
  none(0, 0),
  twenty(1, 447),
  eighty(2, 894);

  const RereadLimit(this.attempts, this.units);
  final int attempts, units;
}

Json _copy(Json value) => jsonDecode(jsonEncode(value)) as Json;

/// The trusted host supplies the original grant, never a model-supplied
/// path or a new query. The loader must enforce its own live scope too.
typedef ReopenSource = FutureOr<Json> Function();

/// Compare the receipt with the host's live grant ledger. This check gets
/// no text, so it cannot restore a folded passage or create a new reference.
typedef CurrentSource = bool Function(String ref, String fingerprint);

final class EvidenceWindow {
  EvidenceWindow({
    required this.binding,
    required Json task,
    required this.split,
    required this.quota,
    required this.current,
    required this.currentSource,
    required this.permits,
    this.onMeasure,
  }) : _task = _copy(task) {
    if (binding.rule != evidenceRule ||
        binding.model != OpenAiWriter.sol.id ||
        binding.revision != digest(_task) ||
        task['target'] != binding.target ||
        task['permission'] != binding.permission ||
        task.containsKey('history') ||
        task.containsKey('remaining') ||
        binding.child && task.containsKey('collaboration')) {
      throw const Denied('invalidBinding');
    }
    _guard();
  }

  final ContextBinding binding;
  final Json _task;
  final bool split;
  final RereadLimit quota;
  final bool Function(ContextBinding) current;
  final CurrentSource currentSource;
  final bool Function(Object?) permits;
  final void Function(Json)? onMeasure;

  final _items = <_Entry>[];
  final _index = <String, int>{};
  final _receipts = <String, String>{};
  final _contents = <String, String>{};
  final _actions = <String>{};
  final _reports = <String, int>{};
  final _uses = <String, Json>{};
  final _held = <String, Set<EvidenceHold>>{};
  final _tried = <String>{};
  final _reloads = <int, ReopenSource>{};
  final _active = <int, Json>{};
  final _folded = <int>{};
  int? _directory;
  var _revision = 0, _ticket = 0, _segment = 0;
  var _attempts = 0, _units = 0, _readUs = 0;
  bool _closed = false, _reading = false, _changed = false;
  List<int> _prefix = [], _head = [];

  int get cursor => _items.length;
  Json get usage => {'attempts': _attempts, 'units': _units, 'readUs': _readUs};
  bool hidden(int sequence) => _folded.contains(sequence);

  // Host audit only. A folded entry remains a dependency. This manifest is
  // never submitted as a model view or used to authorize forwarding.
  Json get dependencies => _copy({
    'run': binding.run,
    'work': binding.work,
    'branch': binding.branch,
    'revision': binding.revision,
    'target': binding.target,
    'permission': binding.permission,
    'observer': ?_task['observer'],
    'sources': [for (final e in _items) ...e.sources],
    'reports': [
      for (final r in _reports.entries)
        {
          'run': r.key,
          'digest': digest(_items[r.value - 1].raw['observation']['report']),
          'use': ?_uses[r.key],
        },
    ],
  });

  void invalidate() {
    _closed = true;
    _revision++;
    _active.clear();
    _reloads.clear();
    _prefix = [];
    _head = [];
  }

  void _guard([int? revision, int? ticket]) {
    if (_closed) throw const Denied('staleProjection');
    if (!current(binding) || _closed) {
      invalidate();
      throw const Denied('staleProjection');
    }
    if (revision != null && revision != _revision ||
        ticket != null && ticket != _ticket) {
      throw const Denied('staleProjection');
    }
  }

  /// Include dependencies outside the projected window. A changed grant
  /// closes this run permanently, even if a later grant looks identical.
  void _checkSources(int revision, [int? ticket]) {
    _guard(revision, ticket);
    for (final entry in _receipts.entries) {
      if (!currentSource(entry.key, entry.value)) {
        invalidate();
        throw const Denied('evidenceGap');
      }
    }
    _guard(revision, ticket);
  }

  void _checkTool(Json decision) {
    final name = decision['name'];
    if (!(_task['tools'] as List).any((t) => t['name'] == name)) {
      throw const Denied('unauthorizedTool');
    }
    final Json args = decision['args'];
    if (name == 'search' || name == 'knowledge') {
      if (readText(args['query']).length > 128) {
        throw const Denied('queryLimit');
      }
    }
    if (_actions.contains(digest(decision))) throw const Denied('noProgress');
    if (name == 'read' && split) {
      final page = _directory == null ? null : _items[_directory! - 1];
      if (page == null ||
          !page.locations.any(
            (location) =>
                digest(
                  Map.of(location)
                    ..remove('returned')
                    ..remove('source'),
                ) ==
                digest(args),
          )) {
        throw const Denied('foreignLocation');
      }
    }
  }

  /// Only committed, ordered host events may enter the record. Each run has
  /// its own sequence, source IDs, directory and reader receipts.
  void append(
    int sequence,
    Json raw, {
    ReopenSource? reopen,
    bool protect = false,
  }) {
    final revision = _revision;
    _guard(revision);
    if (sequence != cursor + 1) throw const Denied('eventConflict');
    final e = _Entry(binding, sequence, _copy(raw), protect);
    if (!permits(_copy(e.raw))) throw const Denied('visibility');
    final action = e.raw['decision'];
    if (action?['kind'] == 'tool') _checkTool(action);
    if (split &&
        e.closed &&
        (e.tool == 'read' && e.hits.length != 1 ||
            e.query &&
                (e.hits.isNotEmpty ||
                    e.locations.any((s) => s['returned'] != 0)))) {
      throw const Denied('invalidObservation');
    }
    for (final location in e.locations) {
      _checkScope(_task, location);
    }
    if (e.tool == 'read' && e.hits.isNotEmpty) {
      final Json pin = e.hits.single;
      if (!(action['args'] as Json).entries.every(
        (k) => k.value == pin[k.key],
      )) {
        throw const Denied('foreignLocation');
      }
    }
    final report = e.report;
    if (report != null &&
        (binding.child ||
            !_task.containsKey('collaboration') ||
            _reports.containsKey(report) ||
            action?['kind'] != 'delegate' ||
            action?['name'] != 'wait' ||
            action?['args']?['run'] != report)) {
      throw const Denied('invalidReport');
    }
    final receipts = <String, String>{};
    final contents = <String, String>{};
    for (final hit in e.hits) {
      final ref = readText(hit['ref']);
      final fingerprint = digest(hit);
      if (receipts.containsKey(ref) ||
          _index.containsKey(ref) ||
          report != null && !ref.startsWith('$report/') ||
          !currentSource(ref, fingerprint)) {
        throw const Denied('invalidCitation');
      }
      if (hit['quote'] != null) {
        _checkScope(_task, hit);
        final key = _sourceKey(hit), hash = digest(hit['quote']);
        if ((contents[key] ?? _contents[key] ?? hash) != hash) {
          throw const Denied('evidenceGap');
        }
        contents[key] = hash;
      }
      receipts[ref] = fingerprint;
    }
    if (reopen != null && !e.singleRead) throw const Denied('invalidGrant');
    _guard(revision);
    _items.add(e);
    if (report != null) _reports[report] = sequence;
    _contents.addAll(contents);
    _receipts.addAll(receipts);
    for (final ref in receipts.keys) {
      _index[ref] = sequence;
    }
    if (reopen != null) _reloads[sequence] = reopen;
    if (split && e.query) _directory = e.closed ? sequence : null;
    if (action?['kind'] == 'tool') _actions.add(digest(action));
    _revision++;
  }

  /// Host control. A new hold cannot silently bring a hidden quote back.
  void retain(String ref, EvidenceHold reason) {
    _guard();
    final i = _index[ref];
    if (i == null || hidden(i)) throw const Denied('evidenceGap');
    if (_held.putIfAbsent(ref, () => {}).add(reason)) _revision++;
  }

  /// Closing one reason cannot release another or remove a dependency.
  void resolve(String ref, EvidenceHold reason) {
    _guard();
    if (_held[ref]?.remove(reason) != true) throw const Denied('unknownHold');
    if (_held[ref]!.isEmpty) _held.remove(ref);
    _revision++;
  }

  /// Navigation identifies an event in this run, never an arbitrary range.
  /// Even in-memory rehydration uses this same, non-refundable allowance.
  Future<void> recheck(ContextBinding owner, int sequence) async {
    if (_attempts >= quota.attempts) throw const Denied('rereadLimit');
    _attempts++;
    if (_reading) throw const Denied('busy');
    _guard();
    if (owner != binding || !hidden(sequence)) {
      throw const Denied('invalidReread');
    }
    final loader = _reloads[sequence];
    final entry = _items[sequence - 1];
    if (loader == null || !entry.singleRead) throw const Denied('evidenceGap');
    if (!_tried.add(entry.key!) ||
        _items.any((e) => !hidden(e.seq) && e.key == entry.key)) {
      throw const Denied('invalidReread');
    }
    final expected = entry.hits.single;
    final int length = expected['end'] - expected['start'];
    if (_units + length > quota.units) throw const Denied('rereadLimit');
    final revision = ++_revision;
    _reading = true;
    final clock = Stopwatch()..start();
    try {
      _checkSources(revision);
      final fresh = _copy(await loader());
      final quote = fresh['quote'];
      if (quote is String) _units += quote.length;
      _guard(revision);
      final String ref = expected['ref'];
      if (fresh.containsKey('ref') ||
          !permits(_copy(fresh)) ||
          digest({...fresh, 'ref': ref}) != _receipts[ref]) {
        throw const Denied('evidenceGap');
      }
      _checkSources(revision);
      // Reinsert only the newly authenticated observation, at its original
      // position. Preserve the ID without minting another read grant.
      final raw = _copy(entry.raw);
      raw['observation']['matches'] = [
        {...fresh, 'ref': ref},
      ];
      _active[sequence] = raw;
      _folded.remove(sequence);
      _changed = true;
      _held[ref] = {EvidenceHold.reread};
    } catch (_) {
      invalidate();
      rethrow;
    } finally {
      _readUs += clock.elapsedMicroseconds;
      _reading = false;
    }
  }

  void _validate(Json result, Set<String> visible) {
    final kind = result['kind'];
    if (kind == 'replace' && (binding.child || _task['canEdit'] != true) ||
        kind == 'report' && !binding.child ||
        kind == 'delegate') {
      throw const Denied('unauthorizedAction');
    }
    if (kind == 'tool') _checkTool(result);
    if (kind == 'answer' || kind == 'replace') {
      final pending = _reports.keys.where((r) => !_uses.containsKey(r)).toSet();
      final uses = {for (final u in result['uses'] ?? []) u['run']};
      if (pending.length != uses.length || !pending.containsAll(uses)) {
        throw const Denied('invalidReport');
      }
    }
    for (final String ref in [...?result['refs'], ...?result['counterRefs']]) {
      final seq = _index[ref];
      if (seq == null ||
          !visible.contains(ref) ||
          _items[seq - 1].report != null) {
        throw const Denied('evidenceGap');
      }
      final raw = _active[seq] ?? _items[seq - 1].raw;
      final Json hit = _hits(raw).singleWhere((p) => p['ref'] == ref);
      if (digest(hit) != _receipts[ref]) throw const Denied('evidenceGap');
    }
  }

  /// In a fixed-trace measurement each answer is graded independently.
  /// Ordinary deliveries retain their citations and settle received reports.
  Future<Json> decide({
    required InputBudget budget,
    required Json remaining,
    required Decide script,
    bool preview = false,
  }) async {
    _guard();
    if (_reading) throw const Denied('busy');
    if (integer(remaining['decisions']) == 0 ||
        integer(remaining['time']) == 0) {
      throw const Denied('exhausted');
    }
    final rev = _revision, ticket = ++_ticket;
    _checkSources(rev, ticket);
    final watch = Stopwatch()..start();
    final tail = _copy(remaining);
    final limit = budget.limit;
    final held = {for (final ref in _held.keys) _index[ref]!};
    final plan = _project(
      _items,
      _task,
      tail,
      binding.child,
      limit,
      _folded,
      _active,
      _uses,
      {...held, ?_directory},
    );
    final wire = plan.wire;
    final units = wire.units, bytes = wire.bytes;
    final changed = _changed || plan.hidden.length != _folded.length;
    final prefix = wire.prefix(), head = wire.prefix(taskOnly: true);
    watch.stop();
    if (sharedBytes(_head, bytes) < _head.length ||
        !changed && sharedBytes(_prefix, bytes) < _prefix.length) {
      throw const Denied('prefixConflict');
    }
    final stopped = units > limit;
    final visible = <String>{};
    for (final e in plan.history) {
      for (final hit in _hits(e)) {
        final ref = readText(hit['ref']);
        if (!visible.add(ref) || digest(hit) != _receipts[ref]) {
          throw const Denied('evidenceGap');
        }
      }
    }
    if (!visible.containsAll(_held.keys)) throw const Denied('evidenceGap');
    if (!stopped) {
      wire.verify(plan.view, Breakpoints.spaced, child: binding.child);
      if (!permits(_copy(wire.generation))) throw const Denied('visibility');
    }
    onMeasure?.call({
      'cursor': cursor,
      'limit': limit,
      'before': plan.before,
      'units': units,
      'bytes': bytes.length,
      'buildUs': watch.elapsedMicroseconds,
      'stopped': stopped,
      'wire': sha256.convert(bytes).toString(),
      'segment': _segment + (changed ? 1 : 0),
      'folded': plan.hidden.length,
      'visible': visible.length,
      'dependencies': _index.length,
      'ranges': [
        for (final entry in plan.history)
          if (entry['navigationOnly'] case final Json nav)
            [nav['first'], nav['last']],
      ],
    });
    _checkSources(rev, ticket);
    if (stopped) throw const Denied('inputLimit');
    if (jsonEncode(tail) != jsonEncode(remaining)) {
      throw const Denied('staleProjection');
    }
    _folded.addAll(plan.hidden);
    _active.removeWhere((seq, _) => hidden(seq));
    if (changed) _segment++;
    _changed = false;
    _prefix = prefix;
    _head = head;
    final result = _copy(await script(_copy(plan.view)));
    _guard(rev, ticket);
    if (!permits(_copy(result))) throw const Denied('visibility');
    final decision = Decision.parse(result);
    if (decision.kind == ActionKind.tool && integer(tail['tools']) == 0) {
      throw const Denied('exhausted');
    }
    _validate(decision.data, visible);
    _checkSources(rev, ticket);
    if (jsonEncode(tail) != jsonEncode(remaining)) {
      throw const Denied('staleProjection');
    }
    if (!preview) {
      for (final String ref in [
        ...?result['refs'],
        ...?result['counterRefs'],
      ]) {
        _held.putIfAbsent(ref, () => {}).add(EvidenceHold.citation);
      }
      for (final Json use in result['uses'] ?? []) {
        _uses[use['run']] = _copy(use);
      }
      _revision++;
    }
    return decision.data;
  }
}
