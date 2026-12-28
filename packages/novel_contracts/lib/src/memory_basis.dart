import 'v2/catalog.dart';
import 'v2/validation.dart';
import 'workspace.dart';

/// A half-open UTF-16 range in the exact chapter version bound by the node.
final class ChapterEvidence {
  ChapterEvidence({
    required this.start,
    required this.end,
    required this.text,
  }) {
    if (start < 0 || end <= start || end - start != text.length) {
      throw const FormatException('记忆证据范围无效');
    }
  }

  final int start;
  final int end;
  final String text;

  factory ChapterEvidence.fromJson(Object? value) {
    final j = object(value, {'start', 'end', 'text'});
    return ChapterEvidence(
      start: integer(j['start']),
      end: integer(j['end']),
      text: readText(j['text'], allowEmpty: true),
    );
  }

  Json toJson() => {'start': start, 'end': end, 'text': text};

  void _verify(String body) {
    bool splitsPair(int i) =>
        i > 0 &&
        i < body.length &&
        (body.codeUnitAt(i - 1) & 0xfc00) == 0xd800 &&
        (body.codeUnitAt(i) & 0xfc00) == 0xdc00;
    if (end > body.length ||
        splitsPair(start) ||
        splitsPair(end) ||
        body.substring(start, end) != text) {
      throw const FormatException('记忆证据与指定版本原文不匹配');
    }
  }
}

/// Standalone S1 source contract. Not a field of a format-2 workspace.
/// The predecessor fixes narrative order. Dependencies identify the earlier
/// nodes actually used, which may be a smaller set than the entire prefix.
final class MemoryNodeBasis {
  MemoryNodeBasis({
    required this.id,
    required this.workId,
    required this.chapterId,
    required this.versionId,
    required this.ruleVersion,
    required this.previousId,
    required List<String> dependencies,
    required List<ChapterEvidence> evidence,
  }) : dependencies = List.unmodifiable(dependencies),
       evidence = List.unmodifiable(evidence) {
    for (final field in [id, workId, chapterId, versionId, ruleVersion]) {
      identifier(field);
    }
    optionalIdentifier(previousId);
    uniqueIds(dependencies);
    if (previousId == id || dependencies.contains(id)) {
      throw const FormatException('记忆节点不能引用自身');
    }
  }

  final String id, workId, chapterId, versionId, ruleVersion;
  final String? previousId;
  final List<String> dependencies;
  final List<ChapterEvidence> evidence;

  factory MemoryNodeBasis.fromJson(Object? value) {
    final j = object(value, {
      'id',
      'workId',
      'chapterId',
      'versionId',
      'ruleVersion',
      'previousId',
      'dependencies',
      'evidence',
    });
    return MemoryNodeBasis(
      id: identifier(j['id']),
      workId: identifier(j['workId']),
      chapterId: identifier(j['chapterId']),
      versionId: identifier(j['versionId']),
      ruleVersion: identifier(j['ruleVersion']),
      previousId: optionalIdentifier(j['previousId']),
      dependencies: items(j['dependencies'], identifier),
      evidence: items(j['evidence'], ChapterEvidence.fromJson),
    );
  }

  Json toJson() => {
    'id': id,
    'workId': workId,
    'chapterId': chapterId,
    'versionId': versionId,
    'ruleVersion': ruleVersion,
    'previousId': previousId,
    'dependencies': dependencies,
    'evidence': evidence.map((e) => e.toJson()).toList(),
  };

  /// Validate one ordered historical prefix, not a claim that it is current.
  /// Only backward edges are permitted, so long chains need no recursive DFS.
  static void validatePrefix(NovelWork work, List<MemoryNodeBasis> nodes) {
    final seen = <String>{};
    String? previous;
    for (final (i, node) in nodes.indexed) {
      if (node.workId != work.id ||
          i >= work.chapters.length ||
          node.chapterId != work.chapters[i].id ||
          node.previousId != previous ||
          !node.dependencies.every(seen.contains) ||
          !seen.add(node.id)) {
        throw const FormatException('记忆节点归属、章序或依赖无效');
      }
      final chapter = work.chapters[i];
      final version = chapter.versions
          .where((v) => v.id == node.versionId)
          .firstOrNull;
      if (version == null || version.body.trim().isEmpty) {
        throw const FormatException('记忆来源版本不存在或正文为空');
      }
      for (final item in node.evidence) {
        item._verify(version.body);
      }
      previous = node.id;
    }
  }
}
