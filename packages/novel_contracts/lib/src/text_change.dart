/// A reversible replacement between the longest common prefix and suffix.
/// Offsets are UTF-16 boundaries, even when two emoji share a high surrogate.
class TextChange {
  const TextChange._(this.start, this.end, this.replacement);
  final int start;
  final int end;
  final String replacement;

  static bool _split(String s, int i) =>
      i > 0 &&
      i < s.length &&
      s.codeUnitAt(i - 1) >> 10 == 0x36 &&
      s.codeUnitAt(i) >> 10 == 0x37;

  factory TextChange.between(String before, String after) {
    var start = 0;
    while (start < before.length &&
        start < after.length &&
        before.codeUnitAt(start) == after.codeUnitAt(start)) {
      start++;
    }
    if (_split(before, start) || _split(after, start)) start--;
    var a = before.length;
    var b = after.length;
    while (a > start &&
        b > start &&
        before.codeUnitAt(a - 1) == after.codeUnitAt(b - 1)) {
      a--;
      b--;
    }
    if (_split(before, a) || _split(after, b)) {
      a++;
      b++;
    }
    return TextChange._(start, a, after.substring(start, b));
  }

  String apply(String before) => before.replaceRange(start, end, replacement);

  (String, String) excerpt(String before, {int radius = 32}) {
    var left = (start - radius).clamp(0, start);
    var right = (end + radius).clamp(end, before.length);
    if (_split(before, left)) left--;
    if (_split(before, right)) right++;
    final prefix = '${left > 0 ? '…' : ''}${before.substring(left, start)}';
    final suffix =
        '${before.substring(end, right)}${right < before.length ? '…' : ''}';
    return (
      '$prefix${before.substring(start, end)}$suffix',
      '$prefix$replacement$suffix',
    );
  }
}
