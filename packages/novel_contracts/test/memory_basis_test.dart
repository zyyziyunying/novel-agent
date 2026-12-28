import 'dart:convert';

import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

void main() {
  final work = NovelWork(
    id: 'w',
    title: '来客',
    knowledgeLinks: [],
    proposals: [],
    memories: [],
    discussions: [],
    chapters: [
      for (var i = 1; i <= 2; i++)
        Chapter(
          id: 'ch$i',
          number: i,
          title: '同名章',
          head: 'v2',
          versions: const [
            TextVersion(id: 'v0', body: ''),
            TextVersion(id: 'v1', body: '📚信封'),
            TextVersion(id: 'v2', body: '新稿'),
          ],
        ),
    ],
  );
  Json source(int i) => {
    'id': 'n$i',
    'workId': 'w',
    'chapterId': 'ch$i',
    'versionId': 'v1',
    'ruleVersion': 'r1',
    'previousId': i == 1 ? null : 'n1',
    'dependencies': [if (i > 1) 'n1'],
    'evidence': [
      {'start': 2, 'end': 4, 'text': '信封'},
    ],
  };
  void validate(List<Json> raw) => MemoryNodeBasis.validatePrefix(
    work,
    raw.map(MemoryNodeBasis.fromJson).toList(),
  );

  test('历史节点按原版本校验证据，往返不污染格式 2', () {
    final snapshot = jsonEncode(work.toJson());
    final raw = [source(1), source(2)];
    final nodes = raw.map(MemoryNodeBasis.fromJson).toList();
    MemoryNodeBasis.validatePrefix(work, nodes);
    expect(jsonDecode(jsonEncode(nodes)), raw);
    expect(jsonEncode(work.toJson()), snapshot);
    expect(() => nodes.last.dependencies.clear(), throwsUnsupportedError);
  });

  for (final (label, changes) in <(String, Json)>[
    ('跨作品', {'workId': 'other'}),
    ('同名错章', {'chapterId': 'ch2'}),
    ('缺失版本', {'versionId': 'missing'}),
    ('空章', {'versionId': 'v0'}),
    ('当前版本证据不匹配', {'versionId': 'v2'}),
    ('自引用', {'previousId': 'n1'}),
    (
      '向后文引用形成环',
      {
        'dependencies': ['n2'],
      },
    ),
    ('未知字段', {'future': true}),
  ]) {
    test(
      '拒绝$label',
      () => expect(
        () => validate([
          {...source(1), ...changes},
          source(2),
        ]),
        throwsFormatException,
      ),
    );
  }
  test('拒绝缺失前序、跨链与重复引用', () {
    for (final changes in <Json>[
      {'previousId': null},
      {'previousId': 'other'},
      {
        'dependencies': ['n1', 'n1'],
      },
      {
        'dependencies': ['other'],
      },
    ]) {
      expect(
        () => validate([
          source(1),
          {...source(2), ...changes},
        ]),
        throwsFormatException,
      );
    }
  });
  test('拒绝越界、截断代理对与伪造证据', () {
    for (final (start, end, text) in [
      (3, 5, '封。'),
      (0, 1, '📚'.substring(0, 1)),
      (1, 2, '📚'.substring(1)),
      (2, 4, '信纸'),
    ]) {
      expect(
        () => validate([
          {
            ...source(1),
            'evidence': [
              {'start': start, 'end': end, 'text': text},
            ],
          },
        ]),
        throwsFormatException,
      );
    }
  });
}
