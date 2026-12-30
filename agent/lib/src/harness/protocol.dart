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

enum ActionKind { answer, replace, ask, wait, stop, tool, delegate, report }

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
    if (kind == ActionKind.report) {
      final j = object(raw, {'kind', 'text', 'refs', 'counterRefs', 'gaps'});
      final refs = [
        ...items(j['refs'], readText),
        ...items(j['counterRefs'], readText),
      ];
      items(j['gaps'], readText);
      if (refs.length != refs.toSet().length ||
          readText(j['text']).length > 8192 ||
          jsonEncode(j).length > 16000) {
        throw const FormatException('报告格式无效');
      }
      return Decision._(kind, j, null);
    }
    if (kind == ActionKind.delegate) {
      final j = object(raw, {'kind', 'name', 'args'});
      final fields = switch (j['name']) {
        'spawn' => {
          'key',
          'mode',
          'question',
          'purpose',
          'deliverable',
          'until',
          'stop',
          'refs',
          'preset',
        },
        'followup' => {'key', 'run', 'question'},
        'send' => {'key', 'run', 'ref'},
        'wait' || 'retry' || 'cancel' => {'key', 'run'},
        _ => throw const FormatException('未知协作操作'),
      };
      if (j['name'] == 'spawn' &&
          j['args'] is Json &&
          !(j['args'] as Json).containsKey('preset')) {
        fields.remove('preset');
      }
      final args = object(j['args'], fields);
      for (final entry in args.entries) {
        switch (entry.key) {
          case 'until':
            integer(entry.value);
          case 'refs':
            items(entry.value, readText);
          case 'preset':
            if (entry.value != null) readText(entry.value);
          default:
            if (readText(entry.value).length > 512) {
              throw const FormatException('协作参数过长');
            }
        }
      }
      return Decision._(kind, j, null);
    }
    if (kind == ActionKind.tool) {
      final j = object(raw, {'kind', 'name', 'args'});
      final tool = Tool.values.asNameMap()[j['name']];
      if (tool == null) throw const FormatException('未知工具');
      tool.validate(j['args']);
      return Decision._(kind, j, tool);
    }
    final output = kind == ActionKind.answer || kind == ActionKind.replace;
    final j = object(raw, {
      'kind',
      'text',
      if (output) 'refs',
      if (output && raw.containsKey('uses')) 'uses',
    });
    if (j.containsKey('uses')) {
      final seen = <String>{};
      items(j['uses'], (v) {
        final use = object(v, {'run', 'adopt', 'reason'});
        if (!seen.add(readText(use['run'])) ||
            use['adopt'] is! bool ||
            readText(use['reason']).length > 256) {
          throw const FormatException('报告取舍无效');
        }
        return use;
      });
    }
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
