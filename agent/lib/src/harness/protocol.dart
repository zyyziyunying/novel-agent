import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:novel_contracts/novel_contracts.dart';

String digest(Object value) =>
    sha256.convert(utf8.encode(jsonEncode(sortedJson(value)))).toString();

/// A session can only narrow this registry. All H1 operations are bounded,
/// local and read-only. No model role, SQL, command or pathname arguments.
enum Tool {
  selection({}),
  read({
    'chapter': 'integer',
    'version': 'string',
    'start': 'integer',
    'end': 'integer',
  }),
  search({'query': 'string'}),
  knowledge({'query': 'string'}),
  skill({'id': 'string', 'version': 'string', 'digest': 'string'}),
  diff({'replacement': 'string'});

  const Tool(this.fields);
  final Map<String, String> fields;
  Json get description => {'name': name, 'args': fields, 'effect': 'localRead'};
  Json validate(Object? value) {
    final args = object(value, fields.keys.toSet());
    for (final field in fields.entries) {
      final v = args[field.key];
      if (field.value == 'integer') {
        integer(v);
      } else if (readText(v).length > (this == Tool.diff ? 4096 : 256)) {
        throw const FormatException('参数过长');
      }
    }
    return args;
  }
}

enum ActionKind { answer, replace, ask, wait, stop, tool }

/// The same decoder runs on the script and serialized model paths.
final class Decision {
  Decision._(this.kind, this.data, this.tool);
  final ActionKind kind;
  final Json data;
  final Tool? tool;

  factory Decision.parse(Object? raw) {
    if (raw is! Json) throw const FormatException('需要单个决定');
    final kind = ActionKind.values.asNameMap()[raw['kind']];
    if (kind == null) throw const FormatException('未知决定');
    if (kind == ActionKind.tool) {
      final j = object(raw, {'kind', 'name', 'args'});
      final tool = Tool.values.asNameMap()[j['name']];
      if (tool == null) throw const FormatException('未知工具');
      tool.validate(j['args']);
      return Decision._(kind, j, tool);
    }
    final output = kind == ActionKind.answer || kind == ActionKind.replace;
    final j = object(raw, {'kind', 'text', if (output) 'refs'});
    if (readText(j['text']).length > 8192) throw const FormatException('输出过长');
    if (output) {
      final refs = items(j['refs'], readText);
      if (refs.length != refs.toSet().length) {
        throw const FormatException('重复引用');
      }
    }
    return Decision._(kind, j, null);
  }
}
