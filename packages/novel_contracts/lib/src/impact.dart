import 'dart:convert';
import 'package:crypto/crypto.dart';

import 'story.dart';
import 'v2/validation.dart';
import 'workspace.dart';

String impactId(String kind, List<Object?> fields) =>
    '$kind-${sha256.convert(utf8.encode(jsonEncode(fields)))}';

/// One assertion can be supported by several passages at different times.
/// A removal ends validity, but never deletes the previous assertion.
String factId(String work, Occurrence occurrence) => impactId('fact', [
  work,
  occurrence.subject,
  occurrence.property,
  occurrence.observer,
  occurrence.value,
]);

const conditionTypes = {
  'cause': '事件因果',
  'knowledge': '人物知情',
  'ownership': '物品归属',
  'setup': '伏笔回收',
  'required': '必要条件',
};
const conditionModes = {
  'present': '需要该事实',
  'absent': '此前不能成立',
  'via': '必须来自此处',
  'outcome': '依赖规划结果',
};
const impactOperations = {
  'addCondition',
  'removeCondition',
  'verifyDependencies',
  'resolveImpact',
  'decideCondition',
};

void validateImpact(String op, Json p) {
  switch (op) {
    case 'addCondition':
      object(p, {'target', 'source', 'mode', 'type'});
      identifier(p['target']);
      identifier(p['source']);
      choice(p['mode'], conditionModes.keys.toSet());
      choice(p['type'], conditionTypes.keys.toSet());
    case 'removeCondition':
      object(p, {'id'});
      identifier(p['id']);
    case 'verifyDependencies':
      object(p, {'node'});
      identifier(p['node']);
    case 'resolveImpact':
      object(p, {'id', 'reason'});
      identifier(p['id']);
      readText(p['reason']);
    case 'decideCondition':
      object(p, {'id', 'accept'});
      identifier(p['id']);
      if (p['accept'] is! bool) throw const FormatException('请选择接受或拒绝');
    default:
      throw const FormatException('未知影响操作');
  }
}
