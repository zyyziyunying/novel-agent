import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'workspace.dart';
import 'v2/validation.dart';

/// A capability to request an operation, never a client-supplied manuscript.
final class AuthorRequest {
  AuthorRequest.fromJson(Object? raw) {
    if (raw is! Json) throw const FormatException('需要作者命令');
    final op = readText(raw['op']);
    final fields = switch (op) {
      'start' => {'chapter', 'version', 'start', 'end', 'text'},
      'enable' || 'disable' => {'epoch'},
      'register' => {'root', 'control', 'round', 'draft'},
      'correct' || 'add' => {'root', 'control', 'text'},
      'wake' => {'root', 'control', 'session', 'text'},
      'cancelChild' => {'root', 'control', 'session', 'run'},
      'cancel' || 'retry' || 'resume' => {'root', 'control', 'session'},
      'stop' || 'revoke' || 'reselect' => {'root', 'control'},
      _ => throw const FormatException('未知作者操作'),
    };
    final j = objectWithOptional(
      raw,
      {'id', 'work', 'op', 'revision', ...fields},
      {
        if (op == 'start') 'observer',
        if (op == 'add') 'session',
        if (['start', 'add', 'correct'].contains(op)) 'grants',
      },
    );
    for (final key in j.keys) {
      if ({
        'revision',
        'epoch',
        'control',
        'start',
        'end',
        'round',
      }.contains(key)) {
        integer(j[key]);
      } else if (key == 'grants') {
        uniqueIds(items(j[key], (v) => choice(v, authorGrants)));
      } else if (key == 'text') {
        if (readText(j[key]).length > 1024) throw const FormatException('要求过长');
      } else if (identifier(j[key]).length > 128) {
        throw const FormatException('编号过长');
      }
    }
    data = immutableJson(j) as Json;
  }
  late final Json data;
  String get id => data['id'];
  String get work => data['work'];
  String get op => data['op'];
  String get fingerprint =>
      sha256.convert(utf8.encode(jsonEncode(sortedJson(data)))).toString();
}

const authorGrants = {
  'read',
  'memory',
  'reference',
  'share',
  'delegate',
  'draft',
  'edit',
};
