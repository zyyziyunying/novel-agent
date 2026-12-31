import 'dart:convert';

import 'package:novel_contracts/novel_contracts.dart';

import '../openai_responses.dart' show OpenAiWriter;
import 'bounded_context.dart';
import 'harness.dart';
import 'ledger.dart';
import 'protocol.dart';

Json _copy(Json value) => jsonDecode(jsonEncode(value)) as Json;

/// One index per tree. The frozen H1/H2 loop owns the authoritative event
/// stream and all capabilities. Only the script receives an abridged copy.
final class RunRecords {
  RunRecords(
    this.team, {
    Map<(String, int, String), String> sourceIds = const {},
  }) : _ids = Map.unmodifiable(sourceIds);
  final Delegation team;
  final Map<(String, int, String), String> _ids;
  final _runs = <String, _RunRecord>{};

  _RunRecord _sync(String run) {
    final history = team.historyFor(run);
    final record = _runs.putIfAbsent(run, () {
      if (run == team.leader.id) return _RunRecord(this, run, false);
      final jobs = team.ledger.jobs;
      final job = jobs.singleWhere((j) => j['run'] == run);
      final rec = _RunRecord(this, run, job['spec']['mode'] == 'fresh');
      final prior = jobs
          .takeWhile((j) => j['run'] != run)
          .where((j) => j['session'] == job['session'])
          .lastOrNull;
      if (prior != null) rec.inherit(_sync(prior['run']));
      return rec;
    });
    final n = record.entries.length;
    if (history.length < n ||
        jsonEncode(history.take(n).toList()) !=
            jsonEncode([for (final e in record.entries) e.data])) {
      throw const Denied('historyConflict');
    }
    history.skip(n).forEach(record.append);
    return record;
  }

  List<Json> historyFor(String run, {int after = 0, int? through}) =>
      _sync(run).history(after: after, through: through);

  List<Json> _results(String run) => [
    for (final e in run == team.leader.id ? team.leader.trace : team.trace(run))
      if (e['kind'] == 'end' || e['kind'] == 'waiting')
        {
          'event': e['event'],
          'id': e['result']?['id'],
          'refs': e['result']?['refs'] ?? [],
          'uses': e['result']?['uses'] ?? [],
        },
  ];
  Json auditFor(String run) =>
      _sync(run).audit(team.ledger.events, _results(run));
  Json evidenceFor(String run) => _sync(run).evidence(_results(run).lastOrNull);

  /// Only a registered session can obtain a view. The script sees no
  /// registry or parent handle. H1 still validates the restored decision.
  Future<Json> decide(
    String session,
    Json input,
    Decide script, {
    ReplayView? view,
    ({
      BoundedContext window,
      InputBudget Function() budget,
      VerifyPin verify,
      Set<String> requiredRefs,
    })?
    bounded,
  }) async {
    final lead = session == team.leader.id;
    final String run = lead
        ? session
        : team.ledger.jobs
                  .where((j) => j['session'] == session)
                  .lastOrNull?['run'] ??
              (throw const Denied('foreignTask'));
    if (!team.ledger.valid(run)) throw const Denied('stale');
    final event = (lead ? team.leader.trace : team.trace(run)).lastOrNull;
    if (event?['kind'] != 'decide' ||
        event?['session'] != session ||
        jsonEncode(event?['input']) != jsonEncode(input)) {
      throw const Denied('unboundProjection');
    }
    final record = _sync(run);
    if (jsonEncode(input['history']) != jsonEncode(record.project(null))) {
      throw const Denied('historyConflict');
    }
    final projection = _copy({...input, 'history': record.project(view)});
    if (team.leader.permits?.call(projection) == false) {
      throw const Denied('visibility');
    }
    final Json result;
    if (bounded == null) {
      result = _copy(await script(projection));
    } else {
      if (view == ReplayView.lastTwo) throw const Denied('incompleteHistory');
      final host = team.leader;
      final task = Map.of(projection);
      final history = (task.remove('history') as List).cast<Json>();
      final remaining = task.remove('remaining') as Json;
      final binding = (
        run: run,
        work: host.room.work,
        branch: host.id,
        revision: digest(Delegation.scopeOf(host)),
        target: task['target'] as int,
        permission: task['permission'] as int,
        model: OpenAiWriter.sol.id,
        methods: digest(task['skills'] ?? []),
        rule: projectionRule,
        child: !lead,
      );
      final events = [
        for (final (i, e) in history.indexed) ContextEvent(binding, i + 1, e),
      ];
      result = await bounded.window.decide(
        read: (_) {
          if (!team.ledger.valid(run) ||
              host.enabled?.call() == false ||
              host.selectionCurrent?.call() == false ||
              !host.room.current ||
              host.now() >= host.deadline) {
            throw const Denied('stale');
          }
          return ContextFrame(
            binding: binding,
            task: task,
            events: events,
            remaining: {...remaining, 'time': host.deadline - host.now()},
            budget: bounded.budget(),
            requiredRefs: bounded.requiredRefs,
          );
        },
        script: script,
        verify: bounded.verify,
        permits: host.permits,
      );
    }
    if (!team.ledger.valid(run)) throw const Denied('stale');
    if (view == null) return result;
    final d = record.resolve(Decision.parse(result));
    return d.data;
  }
}

/// A committed context event belongs to the execution that obtained it.
/// A compatible follow-up inherits the prefix, including its original owners.
/// Values never escape this library without a deep copy.
typedef _Entry = ({String run, int sequence, Json data});

final class _RunRecord {
  _RunRecord(this.records, this.run, this.blind);
  final RunRecords records;
  final String run;
  final bool blind;
  final entries = <_Entry>[];
  final hits = <String, Json>{};
  final selections = <String, Json>{};
  final received = <Json>[];
  final reports = <String, Json>{};
  final aliases = <String, String>{};
  final pins = <Json>[];
  final citations = <String>{};

  void inherit(_RunRecord previous) {
    // Same child conversation only. Never reassign an old read to a new run.
    entries.addAll(previous.entries);
    hits.addAll(previous.hits);
    selections.addAll(previous.selections);
    received.addAll(previous.received);
    pins.addAll(previous.pins);
    citations.addAll(previous.citations);
  }

  void append(Json data) {
    final e = (run: run, sequence: entries.length + 1, data: _copy(data));
    entries.add(e);
    final item = e.data;
    final o = item['observation'] as Json?;
    final d = item['decision'];
    final material = item['material'];
    for (final Json hit in material is List ? material : [?material]) {
      received.add(hit);
      _pin(e, hit, 'forwarded', records.team.leader.id);
    }
    if (o == null) return;

    if (d['kind'] == 'tool') {
      if (d['name'] == 'selection') {
        selections[o['ref']] = o;
        _pin(e, o, 'selection', run);
      }
      for (final Json hit in o['matches'] ?? []) {
        hits[hit['ref']] = hit;
        _pin(e, hit, d['name'], run);
      }
      return;
    }
    if (o['run'] case final String child) {
      if ({'spawn', 'retry', 'followup'}.contains(d['name'])) {
        aliases.putIfAbsent(child, () => 'r${aliases.length + 1}');
      }
      if (o['report'] case final Json report) {
        // Replaying an action receipt repeats a frame, never a consumption.
        if (reports.containsKey(child)) return;
        reports[child] = o;
        for (final Json hit in [
          ...report['evidence'],
          ...report['counterEvidence'],
        ]) {
          _pin(e, hit, 'report', child);
        }
      }
    }
  }

  void _pin(_Entry e, Json hit, String via, String owner) {
    final ref = hit['ref'] as String;
    if (via != 'forwarded' && !citations.add(ref)) {
      throw const Denied('invalidCitation');
    }
    final leader = records.team.leader;
    final selection = hit['source'] == null;
    final Json source = selection
        ? leader.selection.visible
        : blind
        ? leader.room.readerSources[hit['version']]!
        : hit;
    final local = via != 'report' && via != 'forwarded' && !selection;
    pins.add({
      'sequence': e.sequence,
      'run': e.run,
      'owner': owner,
      'via': via,
      'ref': ref,
      'work': leader.room.work,
      'source': hit['source'] ?? 'selection',
      'id': selection
          ? source['chapter']
          : records._ids[(
                  hit['source'],
                  source['chapter'],
                  source['version'],
                )] ??
                source['document'] ??
                (hit['source'] == 'prose'
                    ? 'chapter-${source['chapter']}'
                    : source['version']),
      for (final k in ['chapter', 'version', 'start', 'end', 'document'])
        if (source.containsKey(k)) k: source[k],
      'observer': blind ? null : leader.room.observer,
      'digest': digest(hit['quote'] ?? hit['text']),
      'share':
          local &&
              run == leader.id &&
              records.team.allowed &&
              leader.room.canForward(hit, leader.room.until)
          ? {'from': hit['chapter'], 'until': leader.room.until}
          : null,
    });
  }

  List<Json> history({int after = 0, int? through}) {
    final end = through ?? entries.length;
    RangeError.checkValidRange(after, end, entries.length);
    return [for (var i = after; i < end; i++) _copy(entries[i].data)];
  }

  // Host-only audit data, never a source of model instructions or grants.
  Json audit(List<Json> deliveries, List<Json> decisions) => _copy({
    'run': run,
    'cursor': entries.length,
    'events': [
      for (final e in entries)
        {'run': e.run, 'sequence': e.sequence, 'digest': digest(e.data)},
    ],
    'pins': pins,
    'aliases': aliases,
    'reports': [
      for (final r in reports.entries)
        {
          'run': r.key,
          'alias': aliases[r.key],
          'report': r.value['report'],
          for (final kind in ['received', 'consumed'])
            kind: deliveries.singleWhere(
              (event) => event['kind'] == kind && event['run'] == r.key,
            )['id'],
        },
    ],
    'decisions': decisions,
  });

  // H5 evidence is derived directly from the committed indices, including
  // material that has already left the decision view.
  Json evidence(Json? last) {
    final refs = last?['refs'] ?? [];
    final uses = {for (final u in last?['uses'] ?? []) u['run']: u};
    return _copy({
      'selectionCited': selections.keys.any((ref) => refs.contains(ref)),
      'sources': hits.values.toList(),
      'cited': [
        for (final h in hits.values)
          if (refs.contains(h['ref'])) h,
      ],
      'received': received,
      'reports': [
        for (final o in reports.values)
          {
            'run': o['run'],
            'kind': o['report']['kind'],
            'text': o['report']['text'],
            'use': ?uses[o['run']],
            'cited': [
              ...o['report']['evidence'],
              ...o['report']['counterEvidence'],
            ].any((e) => refs.contains(e['ref'])),
            'sources': [
              for (final h in [
                ...o['report']['evidence'],
                ...o['report']['counterEvidence'],
              ])
                if (h['source'] != null) h,
            ],
          },
      ],
    });
  }
}

/// Script-only ablation for comparing host decisions with older observations
/// missing. It is never enabled by H5 or by a model adapter.
enum ReplayView { aliases, lastTwo }

extension _Aliases on _RunRecord {
  List<Json> project(ReplayView? mode) {
    if (mode == null) return [for (final e in entries) e.data];
    final cutoff = mode == ReplayView.lastTwo
        ? entries.reversed
                  .where((e) => e.data['observation'] != null)
                  .skip(2)
                  .firstOrNull
                  ?.sequence ??
              0
        : 0;
    final out = <Json>[];
    for (final e in entries) {
      if (e.sequence <= cutoff && e.data['observation'] != null) continue;
      final item = _copy(e.data);
      out.add(item);
      final d = item['decision'];
      if (d?['kind'] != 'delegate') continue;
      final args = d['args'];
      if (args['run'] case final String run) {
        args['run'] = aliases[run] ?? (throw const Denied('unknownRun'));
      }
      final o = item['observation'] as Json;
      if (o['cancelled'] != null) o['cancelled'] = args['run'];
      if (o['run'] case final String run) {
        final alias = aliases[run] ?? (throw const Denied('unknownRun'));
        o.remove('session');
        o.remove('task');
        o.remove('candidate');
        o['run'] = alias;
        if (o['report'] case final Json report) {
          for (final p in [
            ...report['evidence'],
            ...report['counterEvidence'],
          ]) {
            final ref = p['ref'] as String;
            if (!ref.startsWith('$run/')) throw const Denied('invalidCitation');
            p['ref'] = alias + ref.substring(run.length);
          }
        }
      }
    }
    return out;
  }

  Decision resolve(Decision d) {
    String original(String alias, [String reason = 'unknownRun']) =>
        aliases.entries.where((e) => e.value == alias).firstOrNull?.key ??
        (throw Denied(reason));
    String citation(String ref) {
      final split = ref.indexOf('/');
      if (split < 0) return ref;
      final run = original(ref.substring(0, split), 'invalidCitation');
      final full = run + ref.substring(split);
      if (!reports.containsKey(run) || !citations.contains(full)) {
        throw const Denied('invalidCitation');
      }
      return full;
    }

    final data = d.data;
    if (d.kind == ActionKind.delegate && data['args']['run'] != null) {
      data['args']['run'] = original(data['args']['run']);
    }
    for (final use in data['uses'] ?? []) {
      use['run'] = original(use['run'], 'invalidReport');
    }
    if (data['refs'] case final List refs) {
      data['refs'] = [for (final ref in refs) citation(ref)];
    }
    return d;
  }
}
