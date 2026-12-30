import 'dart:convert';
import 'dart:io';
import 'package:genkit/io.dart';
import 'package:http/http.dart' as http;
import 'package:novel_agent/novel_agent.dart';
import 'package:novel_agent/src/local_http.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';
import 'transactions_test.dart' show seed, w;

void main() {
  for (final other in ['acceptProposal', 'saveChapter', 'rejectProposal']) {
    test('回环两客户端争登记和 $other，验证授权、请求指纹与重启', () async {
      final site = AuthorSite.create();
      var db = site.open();
      await seed(db);
      var service = LibraryService(db);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final router = GenkitRouter();
      server.listen(
        (r) => handleLocalRequest(
          r,
          router: router,
          scoped: (r) => handleScoped(r, db, service),
          snapshot: service.snapshot,
          snapshotPath: '/libraryWorkspace',
          origin: 'http://localhost:4300',
          token: 'fixture',
        ),
      );
      final a = http.Client(), b = http.Client();
      addTearDown(() async {
        a.close();
        b.close();
        await server.close(force: true);
        db.close();
      });
      Future<http.Response> post(
        http.Client client,
        Json j, {
        String token = 'fixture',
        String path = 'author',
      }) => client.post(
        Uri.parse('http://127.0.0.1:${server.port}/v3/$path'),
        headers: {
          'Authorization': 'Bearer $token',
          'content-type': 'application/json',
        },
        body: jsonEncode(j),
      );
      final Json first = {
        'id': 'g',
        'work': w,
        'op': 'start',
        'revision': 7,
        'chapter': 'c2',
        'version': 'version-5',
        'start': 2,
        'end': 11,
        'grants': ['read', 'edit', 'delegate', 'draft'],
        'text': '查证，写两版',
      };
      expect((await post(a, first, token: 'wrong')).statusCode, 401);
      expect((await post(b, {...first, 'body': '跳过审核'})).statusCode, 400);
      final starts = await Future.wait([post(a, first), post(b, first)]);
      expect(starts.map((r) => r.statusCode), [200, 200]);
      expect((await post(b, {...first, 'text': '另一稿'})).statusCode, 409);
      for (
        var i = 0;
        i < 500 &&
            db.authorView(w)['goals'].single['sessions'].single['state'] ==
                'running';
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final g = db.authorView(w)['goals'].single;
      expect(g['sessions'].length, 1);
      Json reg(int i) => {
        'id': 'register$i',
        'work': w,
        'root': 'g',
        'op': 'register',
        'control': 1,
        'round': 1,
        'revision': 7,
        'draft': g['drafts'][i]['id'],
      };
      final rows = await Future.wait([post(a, reg(0)), post(b, reg(1))]);
      expect(rows.map((r) => r.statusCode), unorderedEquals([200, 409]));
      final winner = rows.indexWhere((r) => r.statusCode == 200);
      final result = jsonDecode(rows[winner].body)['result'];
      Json act(String op, String id) => LibraryCommand(
        requestId: id,
        expectedRevision: 8,
        target: CommandTarget.work(w),
        operation: op,
        payload: op == 'saveChapter'
            ? {'chapterId': 'c2', 'body': '作者手改'}
            : {'proposalId': result['proposal']},
      ).toV3();
      final writes = await Future.wait([
        post(a, act('acceptProposal', 'left'), path: 'action'),
        post(b, act(other, 'right'), path: 'action'),
      ]);
      expect(writes.map((r) => r.statusCode), unorderedEquals([200, 409]));
      expect(db.revision, 9);
      db.close();
      db = site.open();
      service = LibraryService(db);
      final replay = await post(b, reg(winner));
      expect(jsonDecode(replay.body)['result'], result);
      expect(db.revision, 9);
      expect(
        (await db.load()).work(w).chapters[1].versions.length,
        lessThanOrEqualTo(3),
      );
      expect(replay.body, isNot(contains('fixture')));
    });
  }
}
