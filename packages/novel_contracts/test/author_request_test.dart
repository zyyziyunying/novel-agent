import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

void main() {
  final base = {'work': 'w', 'id': 'one', 'revision': 3};
  final branch = {...base, 'root': 'g', 'control': 1, 'session': 's'};
  test('收紧后的授权内容被冻结，不能从可变列表事后提权', () {
    final grants = ['read'];
    final raw = {...branch, 'op': 'add', 'text': '再核对', 'grants': grants};
    final q = AuthorRequest.fromJson(raw);
    grants.add('draft');
    expect(q.data['grants'], ['read']);
    expect(q.fingerprint, isNot(AuthorRequest.fromJson(raw).fingerprint));
    expect(
      () => (q.data['grants'] as List).add('draft'),
      throwsUnsupportedError,
    );
  });
  test('未登记权限、重复权限与额外输入被拒绝', () {
    for (final v in [
      null,
      'read',
      ['accept'],
      ['read', 'read'],
      ['write'],
    ]) {
      expect(
        () => AuthorRequest.fromJson({
          ...branch,
          'op': 'add',
          'text': '续写',
          'grants': v,
        }),
        throwsFormatException,
      );
    }
    for (final op in ['resume', 'wake', 'retry', 'cancelChild']) {
      final raw = {
        ...branch,
        'op': op,
        if (op == 'wake') 'text': '答复',
        if (op == 'cancelChild') 'run': 'r/d1/1/1',
      };
      expect(AuthorRequest.fromJson(raw).op, op);
      expect(
        () => AuthorRequest.fromJson({
          ...raw,
          'grants': ['edit'],
        }),
        throwsFormatException,
      );
    }
  });
}
