import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

void main() {
  const chapter = {
    'source': 'leaf',
    'kind': 'chapter',
    'first': 2,
    'last': 2,
    'rule': 's4',
    'status': 'ready',
    'inputs': <String>[],
    'chapter': 'c2',
    'version': 'v2',
  };
  const book = {
    'source': 'root',
    'kind': 'book',
    'first': 2,
    'last': 2,
    'rule': 's4',
    'status': 'ready',
    'inputs': ['leaf'],
  };
  test('摘要目录拒绝未来章、错版、过期输入、孤立节点与循环', () {
    Map<String, SummaryScope> parse(List<Json> nodes, {int until = 2}) =>
        SummaryScope.parse({'until': until, 'root': 'root', 'nodes': nodes});
    expect(parse([chapter, book])['leaf']!.version, 'v2');
    expect(() => parse([chapter, book], until: 1), throwsFormatException);
    expect(
      () => parse([
        {...chapter, 'version': null},
        book,
      ]),
      throwsFormatException,
    );
    expect(
      () => parse([
        {...chapter, 'status': 'stale'},
        book,
      ]),
      throwsFormatException,
    );
    expect(
      () => parse([
        {...chapter, 'source': 'orphan'},
        chapter,
        book,
      ]),
      throwsFormatException,
    );
    expect(
      () => parse([
        chapter,
        {
          ...book,
          'inputs': ['root'],
        },
      ]),
      throwsFormatException,
    );
  });
}
