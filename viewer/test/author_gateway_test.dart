import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:novel_workbench/src/gateway.dart';
import 'package:novel_workbench/src/library_gateway.dart';

void main() {
  for (final committed in [true, false]) {
    test('断线重连 · 已提交 $committed · 按原请求查询或重放', () async {
      final q = AuthorRequest.fromJson({
        'id': 'r',
        'op': 'register',
        'work': 'book',
        'root': 'g',
        'control': 1,
        'round': 1,
        'revision': 7,
        'draft': 'b',
      });
      final attempts = <String>[];
      final receipt = {'work': 'book', 'request': 'r', 'proposal': 'p'};
      ScopedGateway connect() => ScopedGateway(
        endpoint: Uri.parse('http://localhost'),
        token: 'offline',
        client: MockClient((request) async {
          expect(request.url.path, '/v3/author');
          if (request.method == 'POST') {
            attempts.add(request.body);
            if (attempts.length == 1) throw http.ClientException('offline');
          } else {
            expect(request.url.queryParameters['request'], 'r');
          }
          return http.Response(
            jsonEncode({
              'apiVersion': 3,
              'revision': 8,
              'work': 'book',
              if (committed) 'receipt': receipt,
              'result': receipt,
            }),
            200,
          );
        }),
      );
      final original = connect();
      await expectLater(
        original.submitAuthor(q),
        throwsA(isA<GatewayFailure>()),
      );
      final next = connect()..resume(original);
      original.close();
      await next.authorView('book');
      if (!committed) await next.submitAuthor(next.pendingAuthor!);
      expect(next.pendingAuthor, isNull);
      expect(attempts.length, committed ? 1 : 2);
      expect(attempts.toSet().length, 1);
      next.close();
    });
  }
}
