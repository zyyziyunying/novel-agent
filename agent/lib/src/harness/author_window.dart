// H8.3 only. The format-7 host owns the transaction and live grants.
// Feed only new, complete, unprojected observations to one run's window.
import 'dart:convert';

import 'package:novel_contracts/novel_contracts.dart';

import '../openai_responses.dart' show OpenAiWriter;
import 'bounded_context.dart' show InputBudget;
import 'context_wire.dart';
import 'evidence_window.dart';
import 'harness.dart' show Decide;
import 'ledger.dart' show Denied;
import 'protocol.dart';

Json _clone(Json value) => jsonDecode(jsonEncode(value)) as Json;

final class AuthorWindow {
  AuthorWindow({
    required Json context,
    required this.run,
    required this.current,
    required this.permits,
    this.limit = 16384,
  }) : _context = _clone(context) {
    if (limit <= 0 || limit > 16384) throw const Denied('inputLimit');
  }

  final Json _context;
  final String run;
  final int limit;
  final bool Function() current;
  final bool Function(Object?) permits;
  final _prefix = <String>[];
  final _receipts = <String, String>{};
  EvidenceWindow? _window;
  String? _header;
  Json? _pending;
  int _previousAttempt = 0;
  bool _terminal = false;
  Json? _measurement;
  bool _busy = false;
  bool _closed = false;
  final _frames = <Json>[];
  bool get _child => run != 'lead';

  List<Json> get frames => _frames.map(_clone).toList();
  Json get dependencies => _window!.dependencies;
  Json get usage => _window!.usage;
  void close() {
    _closed = true;
    _window?.invalidate();
  }

  // The existing checkpoint verifier revalidates the authority in SQLite
  // both before this callback and at settlement. Compare the actual returned
  // slice against that exact session's original grant as well.
  void _admit(Json entry) {
    if (entry.containsKey('navigationOnly')) {
      throw const Denied('historyConflict');
    }
    var offset = 0;
    for (final Json hit in entry['observation']?['matches'] ?? []) {
      offset++;
      final String ref = readText(hit['ref']);
      final List granted = _context['history']?['pins'] ?? [];
      final quote = readText(hit['quote']);
      if (_child ||
          ref != '$run/e$_previousAttempt-$offset' ||
          _receipts.containsKey(ref) ||
          hit['observer'] != _context['history']?['observer'] ||
          hit['observer'] != _context['observer'] ||
          !granted.any(
            (p) =>
                p['digest'] == digest(quote) &&
                const [
                  'chapter',
                  'version',
                  'start',
                  'end',
                  'source',
                ].every((k) => p[k] == hit[k]),
          )) {
        throw const Denied('invalidCitation');
      }
      _receipts[ref] = digest(hit);
    }
    _window!.append(_prefix.length + 1, entry);
    _prefix.add(digest(entry));
  }

  Json get scope {
    final Json? h = _context['history'];
    return {
      'kind': h?['kind'] ?? 'none',
      'first': h?['first'] ?? 0,
      'last': h?['last'] ?? 0,
      'until': h?['until'] ?? 0,
    };
  }

  void _sync(Json input) {
    final task = Map.of(input)..remove('remaining');
    final List items = task.remove('history');
    final expected = _pending;
    final count = expected == null
        ? 0
        : ['ask', 'wait'].contains(expected['kind'])
        ? 2
        : 1;
    if (items.length != _prefix.length + count ||
        expected != null &&
            (digest(items[_prefix.length]['decision'] ?? {}) !=
                    digest(expected) ||
                (count == 1 && items.last['observation'] == null) ||
                (count == 2 &&
                    (items.last['author'] is! String ||
                        items[_prefix.length]['observation'] != null)))) {
      throw const Denied('historyConflict');
    }
    final List grants = _context['grants'];
    if (!_child) {
      final Json? h = _context['history'];
      if (h != null &&
          (h['work'] != _context['basis']['work'] ||
              h['read'] != true ||
              h['until'] >= _context['basis']['number'] ||
              h['observer'] != _context['observer'])) {
        throw const Denied('invalidBinding');
      }
      final catalog = <Json>[
        if (grants.contains('read') && h?['kind'] == 'prose')
          for (final p in h!['pins'])
            {
              for (final k in ['chapter', 'version', 'start', 'end']) k: p[k],
            },
      ];
      if (digest(task['catalog'] ?? []) != digest(catalog) ||
          (task['tools'] as List).any(
            (t) => switch (t['name']) {
              'read' || 'search' =>
                !grants.contains('read') || _context['observer'] != null,
              'knowledge' => !grants.contains('memory'),
              _ => true,
            },
          )) {
        throw const Denied('visibility');
      }
    }
    if (task.containsKey('scope') ||
        task['policy'] != 'h7-offline' ||
        task['until'] != _context['basis']['number'] ||
        task.containsKey('collaboration') && !grants.contains('delegate') ||
        task['target'] != _context['target'] ||
        task['permission'] != _context['permission'] ||
        !_child &&
            (task['goal'] != _context['instruction'] ||
                task['observer'] != _context['observer'] ||
                task['canEdit'] !=
                    (_context['grants'] as List).contains('edit') ||
                digest(task['selection']) !=
                    digest(jsonDecode(_context['selection']))) ||
        _child &&
            (!grants.contains('delegate') ||
                task['goal'] != '独立阅读选段，报告直观感受。' ||
                task['canEdit'] != false ||
                (task['tools'] as List).isNotEmpty ||
                digest(task['selection'] ?? {}) !=
                    digest(jsonDecode(_context['selection'])) ||
                task.containsKey('observer') ||
                task.containsKey('catalog') ||
                task.containsKey('collaboration'))) {
      throw const Denied('invalidBinding');
    }
    task['scope'] = _child
        ? {'kind': 'none', 'first': 0, 'last': 0, 'until': 0}
        : scope;
    final header = digest(task);
    if (_header != null && _header != header || items.length < _prefix.length) {
      throw const Denied('historyConflict');
    }
    _header = header;
    final binding = (
      run: run,
      work: _context['basis']['work'] as String,
      branch: digest([
        _context['basis']['library'],
        _context['root'],
        _context['session'],
      ]),
      revision: header,
      target: _context['target'] as int,
      permission: _context['permission'] as int,
      model: OpenAiWriter.sol.id,
      methods: digest([]),
      rule: evidenceRule,
      child: _child,
    );
    _window ??= EvidenceWindow(
      binding: binding,
      task: task,
      split: false,
      quota: RereadLimit.none,
      current: (b) => !_closed && b == binding && current(),
      currentSource: (ref, hash) => _receipts[ref] == hash,
      permits: permits,
      onMeasure: (row) => _measurement = row,
    );
    for (final (i, raw) in items.indexed) {
      if (i < _prefix.length) {
        if (digest(raw) != _prefix[i]) throw const Denied('historyConflict');
      } else {
        _admit(raw);
      }
    }
  }

  /// Fixed spawn/wait commands belong to the outer host. They never get an
  /// actor view, cannot produce a draft, and must appear in the next prefix.
  Future<Json> decide(
    Json input, {
    required int attempt,
    Decide? actor,
    Json? schedule,
  }) async {
    if (_busy) throw const Denied('busy');
    if (_closed || _terminal || !current()) {
      close();
      throw const Denied('staleProjection');
    }
    final before = _frames.length;
    _busy = true;
    try {
      final raw = _clone(input);
      final remaining = raw['remaining'] as Json;
      final outer = ContextWire.build(
        raw,
        Breakpoints.spaced,
        child: _child,
      ).units;
      if (outer > 16384) throw const Denied('inputLimit');
      if (attempt <= _previousAttempt || attempt > 10) {
        throw const Denied('historyConflict');
      }
      final previous = _prefix.length;
      _sync(raw);
      int units(Iterable events) => events.fold<int>(
        0,
        (n, e) =>
            n +
            List<Json>.from(
              e['observation']?['matches'] ?? [],
            ).fold<int>(0, (u, h) => u + (h['quote'] as String).length),
      );
      final history = raw['history'] as List;
      final row = <String, dynamic>{
        'run': run,
        'attempt': attempt,
        'outer': outer,
        'originalUnits': units(history.skip(previous)),
        'hydratedUnits': units(history.take(previous)),
        'msLeft': remaining['time'],
        'visible': <String>[],
        'ranges': <List<int>>[],
        'units': 0,
        'view': null,
      };
      _frames.add(row);
      Json result;
      if (schedule != null) {
        final command = Decision.parse(_clone(schedule)).data;
        if (actor != null ||
            _child ||
            command['kind'] != 'delegate' ||
            !(_context['grants'] as List).contains('delegate') ||
            !['spawn', 'wait'].contains(command['name']) ||
            command['name'] == 'spawn' && command['args']['mode'] != 'fresh') {
          throw const Denied('unauthorizedAction');
        }
        result = command;
      } else {
        if (actor == null) throw const Denied('unauthorizedAction');
        result = await _window!.decide(
          budget: InputBudget(
            single: limit,
            window: 32768,
            output: 2048,
            margin: 512,
            remaining: 1000000,
            reserved: 0,
            finish: 0,
          ),
          remaining: remaining,
          script: (view) async {
            final measured = _measurement!;
            final stable = _clone(view);
            stable['remaining']['time'] = 0;
            row.addAll({
              'units': measured['units'],
              'ranges': measured['ranges'],
              'view': digest(stable),
              'visible': [
                for (final item in view['history'])
                  for (final h in item['observation']?['matches'] ?? [])
                    h['ref'],
              ],
            });
            return actor(view);
          },
        );
      }
      if (!current() || _closed) throw const Denied('staleProjection');
      // All H8.3 drafts are evidence-backed. Free writing in the general
      // protocol can still omit references outside this isolated adapter.
      if (result['kind'] == 'replace' && (result['refs'] as List).isEmpty) {
        throw const Denied('evidenceGap');
      }
      _previousAttempt = attempt;
      _terminal = !['tool', 'delegate', 'ask', 'wait'].contains(result['kind']);
      _pending = _clone(result);
      row.addAll({
        'decision': _clone(result),
        'kind': result['kind'],
        'refs': List<String>.from(result['refs'] ?? []),
      });
      return result;
    } on Denied catch (e) {
      if (_frames.length > before) {
        _frames.last.addAll({
          'kind': 'blocked',
          'reason': e.reason,
          'refs': [],
        });
      }
      close();
      rethrow;
    } catch (_) {
      close();
      rethrow;
    } finally {
      _busy = false;
    }
  }
}
