import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

void main() {
  final plan = <String, dynamic>{
    'point': 'p',
    'version': 'v1',
    'first': 12,
    'last': 14,
    'title': '拆信',
    'actors': ['林舟'],
    'outcomes': ['拆信', '揭名'],
    'requires': '持有信封',
    'dependencies': [],
  };
  test('规划版本及命令可往返，拒绝未知字段、空目标、重复目标或无效前置关系', () {
    expect(ChapterPlan.fromJson(plan).toJson(), plan);
    final command = LibraryCommand(
      requestId: 'save',
      expectedRevision: 0,
      target: CommandTarget.work('w'),
      operation: 'savePlan',
      payload: plan,
    );
    expect(
      LibraryCommand.fromV3(command.toV3()).fingerprint,
      command.fingerprint,
    );
    for (final change in <Json>[
      {'unknown': 1},
      {'last': 11},
      {'first': 0},
      {
        'actors': ['林舟', '林舟'],
      },
      {'outcomes': []},
      {
        'outcomes': ['拆', '拆'],
      },
      {
        'dependencies': ['v1'],
      },
    ]) {
      expect(
        () => ChapterPlan.fromJson({...plan, ...change}),
        throwsFormatException,
      );
    }
    expect(
      () => LibraryCommand.fromV3({
        ...command.toV3(),
        'target': CommandTarget.catalog().toJson(),
      }),
      throwsFormatException,
    );
  });
  test('记录一次事件不能用别处证据替换节点依据', () {
    final basis = MemoryNodeBasis(
      id: 'n',
      workId: 'w',
      chapterId: 'c',
      versionId: 'v',
      ruleVersion: '1',
      previousId: null,
      dependencies: [],
      evidence: [],
    );
    final event = Occurrence.fromJson({
      'subject': '信',
      'property': '状态',
      'value': '已拆',
      'observer': null,
      'actors': [],
      'dependencies': [],
      'operation': 'set',
      'evidence': {'text': '拆', 'start': 0, 'end': 1},
    });
    expect(
      () => ChapterNode(number: 1, basis: basis, events: [event]),
      throwsFormatException,
    );
    final empty = ChapterNode(number: 1, basis: basis, events: []);
    expect(ChapterNode.fromJson(empty.toJson()).toJson(), empty.toJson());
  });
}
