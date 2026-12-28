import 'v2/discussion.dart';
import 'v2/validation.dart';
import 'v2/knowledge.dart';
import 'workspace.dart';

/// Source pins are for the host. Only a role's authorized projection leaves it.
class TaskSnapshot {
  TaskSnapshot.fromJson(Object? value)
    : data =
          immutableJson(
                object(value, {
                  'id',
                  'request',
                  'basis',
                  'operation',
                  'number',
                  'until',
                  'node',
                  'plans',
                  'policy',
                  'selection',
                  'generation',
                  'reads',
                  'warnings',
                  'provider',
                  'instruction',
                }),
              )
              as Json {
    identifier(data['id']);
    identifier(data['request']);
    identifier(data['provider']);
    readText(data['instruction']);
    choice(data['operation'], {
      'proposeChapter',
      'proposeEdit',
      'sendDiscussionMessage',
    });
    integer(data['number']);
    integer(data['until']);
    optionalIdentifier(data['node']);
    identifier(data['policy']);
    items(data['plans'], identifier);
    items(data['warnings'], readText);
    items(data['reads'], (r) {
      if (r is! Json) throw const FormatException('读取项无效');
      identifier(r['kind']);
      readText(r['reason']);
      return r;
    });
    final until = data['until'] as int;
    final number = data['number'] as int;
    const mismatch = FormatException('任务输入不属于固定来源或叙事时点');
    if (until > basis.chapterHeads.length ||
        number !=
            until + (data['operation'] == 'sendDiscussionMessage' ? 0 : 1)) {
      throw mismatch;
    }
    for (final step in [data['selection'], data['generation']]) {
      if (step == null && data['generation'] != null) continue;
      if (step is! Json ||
          step['input'] is! Json ||
          step['usage'] is! Json ||
          integer(step['units'], minimum: 1) > 32000) {
        throw const FormatException('任务输入无效');
      }
      final input = step['input'] as Json;
      if (input['workId'] != basis.workId ||
          input['until'] != until ||
          input['memory'] is! Json ||
          input['memory']['id'] != data['node']) {
        throw mismatch;
      }
      for (final key in ['acceptedChapters', 'evidence']) {
        if (key == 'evidence' && !input.containsKey(key)) continue;
        items(input[key], (f) {
          if (f is! Json ||
              basis.chapterHeads[identifier(f['chapterId'])] !=
                  identifier(f['versionId']) ||
              integer(f['number'], minimum: 1) >
                  (key == 'acceptedChapters' &&
                          data['operation'] == 'proposeEdit'
                      ? number
                      : until) ||
              integer(f['end']) - integer(f['start']) !=
                  readText(f['body'], allowEmpty: true).length) {
            throw mismatch;
          }
          return f;
        });
      }
      if (identical(step, data['selection']) &&
          input.containsKey('knowledgeDocuments')) {
        throw mismatch;
      }
    }
    final gen = data['generation']['input'] as Json;
    final refs = items(gen['readDocuments'], DocumentReference.fromJson);
    final docs = items(gen['knowledgeDocuments'], (v) {
      if (v is! Json ||
          v['version'] is! Json ||
          v['version']['id'] != v['versionId']) {
        throw mismatch;
      }
      return DocumentReference.fromJson({
        for (final k in ['libraryId', 'documentId', 'versionId']) k: v[k],
      });
    });
    if (refs.length != docs.length ||
        refs.toSet().length != refs.length ||
        !refs.every(basis.documents.contains) ||
        !refs.indexed.every((r) => docs[r.$1] == r.$2)) {
      throw mismatch;
    }
  }
  final Json data;
  late final GenerationBasis basis = GenerationBasis.fromJson(data['basis']);
  String get id => data['id'];
  Json project(String role) {
    if (role == 'selector' && data['selection'] != null) {
      return data['selection']['input'];
    }
    if (role == 'reviewer' ||
        role == 'writer' && data['operation'] != 'sendDiscussionMessage' ||
        role == 'discussion' && data['operation'] == 'sendDiscussionMessage') {
      return data['generation']['input'];
    }
    throw const FormatException('该角色不能使用此任务输入');
  }
}
