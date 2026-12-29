import 'dart:convert';
import 'workspace.dart';
import 'model_settings.dart';
import 'v2/validation.dart';

const workflowKinds = {
  'plan': '只推演规划',
  'write': '起草下一章',
  'edit': '改写选段',
  'review': '审查已有提案',
  'memory': '补建与核对',
};
const workflowRoles = {
  'plan': '规划',
  'write': '写作',
  'edit': '改稿',
  'continuity': '一致性审查',
  'style': '文笔审查',
  'memory': '记忆提取与回放',
  'impact': '本地影响核对',
};
const workflowStatuses = {
  'waiting': '未执行',
  'running': '执行中',
  'completed': '已完成',
  'interrupted': '已中断',
  'failed': '失败',
  'stale': '来源已变化',
};
const reviewRoles = {'continuity', 'style'};

/// A resume request never carries replacement instructions or a new target.
class WorkflowRequest {
  WorkflowRequest.fromJson(Object? value)
    : data =
          immutableJson(
                objectWithOptional(
                  value,
                  {'id', 'work', 'kind', 'revision', 'options'},
                  {'modelSettings', 'previousTask'},
                ),
              )
              as Json {
    identifier(data['id']);
    identifier(data['work']);
    integer(data['revision']);
    choice(data['kind'], {...workflowKinds.keys, 'resume'});
    if (data['options'] is! Json) throw const FormatException('缺少任务参数');
    if (data.containsKey('modelSettings')) {
      GenerationSettings.fromJson(data['modelSettings']);
    }
    if (data.containsKey('previousTask')) identifier(data['previousTask']);
    if (kind == 'resume' && data.length != 5) {
      throw const FormatException('继续任务不能替换配置');
    }
    final o = options;
    switch (kind) {
      case 'plan':
        object(o, {'first', 'count', 'instruction'});
        integer(o['first'], minimum: 1);
        if (integer(o['count'], minimum: 1) > 10) {
          throw const FormatException('一次可规划 1 到 10 章');
        }
        readText(o['instruction']);
      case 'write':
      case 'edit':
        objectWithOptional(
          o,
          {
            'instruction',
            'reviews',
            if (kind == 'edit') ...{'chapterId', 'start', 'end'},
          },
          {'viewpoint', 'withhold'},
        );
        readText(o['instruction']);
        if (o.containsKey('viewpoint')) readText(o['viewpoint']);
        if (o.containsKey('withhold')) readText(o['withhold']);
        if (kind == 'edit') {
          identifier(o['chapterId']);
          if (integer(o['start']) >= integer(o['end'])) {
            throw const FormatException('请选择非空选段');
          }
        }
      case 'review':
        object(o, {'proposalId', 'reviews'});
        identifier(o['proposalId']);
      case 'memory':
      case 'resume':
        object(o, {});
    }
    if (o.containsKey('reviews')) {
      final roles = items(o['reviews'], (v) => choice(v, reviewRoles));
      uniqueIds(roles);
      if (roles.isEmpty && kind == 'review') {
        throw const FormatException('请至少选择一项审查');
      }
    }
  }
  final Json data;
  String get canonical => jsonEncode(sortedJson(data));
  String get id => data['id'];
  String get work => data['work'];
  String get kind => data['kind'];
  int get revision => data['revision'];
  Json get options => data['options'];
  List<String> get steps => [
    if (kind != 'review' && kind != 'resume') kind,
    ...List<String>.from(options['reviews'] ?? []),
    if (kind == 'memory') 'impact',
  ];
}
