import 'package:novel_contracts/novel_contracts.dart';

import 'protocol.dart';

bool _split(String text, int at) =>
    at > 0 &&
    at < text.length &&
    text.codeUnitAt(at - 1) >> 10 == 0x36 &&
    text.codeUnitAt(at) >> 10 == 0x37;

/// The host owns the baseline. Only the selected text leaves this boundary.
final class Selection {
  Selection(
    this.work,
    this.chapter,
    this.version,
    this.body,
    this.start,
    this.end,
  ) {
    readText(work);
    readText(chapter);
    readText(version);
    if (start < 0 ||
        end > body.length ||
        start >= end ||
        _split(body, start) ||
        _split(body, end)) {
      throw const FormatException('选段边界无效');
    }
  }
  final String work, chapter, version, body;
  final int start, end;
  Json get visible => {
    'chapter': chapter,
    'version': version,
    'start': start,
    'end': end,
    'text': body.substring(start, end),
  };
  String replace(String fragment) {
    final result = body.replaceRange(start, end, readText(fragment));
    if (result.length > 100000) throw const FormatException('整章超长');
    return result;
  }
}

/// A grant names a single versioned slice. Its trusted loader must read that
/// slice only. It is never passed to a script, skill or model.
enum Source { prose, fact, document, plan, memory }

final class Passage {
  const Passage({
    required this.work,
    required this.chapter,
    required this.version,
    required this.start,
    required this.end,
    required this.load,
    this.source = Source.prose,
    this.observer,
    this.document,
    this.hidden = false,
    this.readerVisible = false,
    this.transferable = false,
    this.valid = true,
    this.current,
  });
  final String work, version;
  final int chapter, start, end;
  final String? Function() load;
  final Source source;
  final String? observer;
  final DocumentReference? document;
  final bool hidden, valid, readerVisible, transferable;
  final bool Function()? current;
  Json get pin => {
    'chapter': chapter,
    'version': version,
    'start': start,
    'end': end,
    if (document != null) 'document': knowledgeKey(document!),
    if (observer != null && source == Source.fact) 'observer': observer,
  };
}

final class ReadingRoom {
  factory ReadingRoom(
    String work,
    int until,
    Iterable<Passage> grants, {
    String? observer,
    Iterable<DocumentReference> adopted = const [],
    int limit = 4096,
  }) {
    readText(work);
    integer(until);
    final keys = adopted.map(knowledgeKey).toSet();
    final permitted = <Passage>[];
    final seen = <String>{};
    for (final g in grants) {
      if (g.work != work || g.chapter > until || g.hidden || !g.valid) continue;
      if (g.observer != null && g.observer != observer) continue;
      if (g.source == Source.fact && g.observer == null) continue;
      if (g.source == Source.document &&
          (g.document == null ||
              g.document!.versionId != g.version ||
              !keys.contains(knowledgeKey(g.document!)))) {
        continue;
      }
      if (g.source != Source.document && g.document != null) continue;
      if (g.current?.call() == false) continue;
      if (g.chapter < 1 ||
          g.start < 0 ||
          g.end <= g.start ||
          g.version.trim().isEmpty ||
          !seen.add(digest([g.source.name, g.pin]))) {
        throw const FormatException('无效或重复的授权区间');
      }
      permitted.add(g);
    }
    return ReadingRoom._(
      work,
      until,
      observer,
      List.unmodifiable(permitted),
      integer(limit, minimum: 1),
    );
  }
  const ReadingRoom._(
    this.work,
    this.until,
    this.observer,
    this._grants,
    this.limit,
  );
  final String work;
  final String? observer;
  final int until, limit;
  final List<Passage> _grants;
  List<Json> get catalog => [
    for (final g in _grants)
      if (g.source == Source.prose) g.pin,
  ];

  /// Derive capabilities from this already filtered set. Blind readers get
  /// only explicitly published prose with local, non-semantic version keys.
  ReadingRoom restrict(int cutoff, {required bool fresh}) {
    if (cutoff > until || cutoff < 0) throw const FormatException('越界');
    final selected = <Passage>[];
    for (final g in _grants) {
      if (!g.transferable || g.chapter > cutoff) continue;
      if (!fresh) {
        selected.add(g);
        continue;
      }
      if (!g.readerVisible || g.source != Source.prose || g.observer != null) {
        continue;
      }
      selected.add(
        Passage(
          work: work,
          chapter: g.chapter,
          version: 'visible-${selected.length + 1}',
          start: g.start,
          end: g.end,
          load: g.load,
          current: g.current,
          readerVisible: true,
        ),
      );
    }
    return ReadingRoom._(
      work,
      cutoff,
      fresh ? null : observer,
      List.unmodifiable(selected),
      limit,
    );
  }

  /// Resolve local blind-reader aliases only on the receiving side.
  Map<String, Json> get readerSources {
    final visible = _grants.where(
      (g) =>
          g.transferable &&
          g.readerVisible &&
          g.source == Source.prose &&
          g.observer == null,
    );
    return {for (final (i, g) in visible.indexed) 'visible-${i + 1}': g.pin};
  }

  // Revalidate the source grant for explicit forwarding too. A parent
  // possessing a valid citation does not imply permission to transfer it.
  bool canForward(Json hit, int cutoff) => _grants.any(
    (g) =>
        g.transferable &&
        g.chapter <= cutoff &&
        g.source == Source.prose &&
        g.pin.entries.every((field) => hit[field.key] == field.value) &&
        g.current?.call() != false,
  );

  bool get current => _grants.every((g) => g.current?.call() != false);

  /// Filtering precedes ordering and counting. Include a bounded coverage log
  /// even for misses. A match never authorizes a wider follow-up read.
  Json query(
    Tool tool,
    Json args,
    String Function() reference,
    void Function(Passage) check,
  ) {
    final exact = tool == Tool.read;
    final candidates = _grants.where(
      (g) => switch (tool) {
        Tool.read => g.source == Source.prose && digest(g.pin) == digest(args),
        Tool.search => g.source != Source.fact && g.source != Source.memory,
        Tool.knowledge => g.source == Source.fact || g.source == Source.memory,
        _ => false,
      },
    );
    if (exact && candidates.isEmpty) throw const FormatException('未获准的区间');
    final scanned = <Json>[], matches = <Json>[];
    var units = 0, truncated = false, missing = false;
    for (final g in candidates) {
      if (scanned.length >= 32 ||
          matches.length >= 8 ||
          units + g.end - g.start > limit) {
        truncated = true;
        break;
      }
      check(g);
      final text = g.load();
      check(g);
      if (text != null && text.length != g.end - g.start) {
        throw const FormatException('区间不符');
      }
      final hit =
          text != null && (exact || text.contains(args['query'] as String));
      final range = {...g.pin, 'source': g.source.name};
      scanned.add({
        ...range,
        'units': text?.length ?? 0,
        'returned': hit ? text.length : 0,
        if (text != null) 'digest': digest(text),
        if (text == null) 'missing': true,
      });
      if (text == null) {
        missing = true;
        continue;
      }
      units += text.length;
      if (hit) matches.add({...range, 'quote': text, 'ref': reference()});
    }
    return {
      'scanned': scanned,
      'matches': matches,
      'truncated': truncated,
      if (truncated || missing || matches.isEmpty) 'gap': '仅覆盖已读范围，未读到不能证明不存在',
    };
  }
}
