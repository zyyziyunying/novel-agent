import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

void main() {
  test('差异可逆且局部预览不切开 UTF-16 代理对', () {
    for (final before in ['', '甲。\n甲。', '🚢林舟🚣', '甲🙂乙', '重复' * 100]) {
      for (final after in ['', '甲。\n甲！', '🚣林舟🚢', '甲🙃乙', before]) {
        final diff = TextChange.between(before, after);
        expect(diff.apply(before), after);
        final excerpt = diff.excerpt(before, radius: 1);
        expect(
          excerpt.$1.runes.any((v) => v >= 0xd800 && v <= 0xdfff),
          isFalse,
        );
        expect(
          excerpt.$2.runes.any((v) => v >= 0xd800 && v <= 0xdfff),
          isFalse,
        );
      }
    }
    final before = '${'甲' * 100}已拆信${'乙' * 100}';
    final pair = TextChange.between(
      before,
      before.replaceFirst('已', '未'),
    ).excerpt(before);
    expect(pair.$1.length, lessThan(80));
    expect(pair.$2, contains('未拆信'));
  });
}
