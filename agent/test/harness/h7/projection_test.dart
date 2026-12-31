import 'dart:convert';
import 'dart:io';

import 'package:novel_agent/src/harness/run_record.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:test/test.dart';

import '../h2/scenario.dart';
import 'baseline.dart';

void main() {
  final golden = jsonDecode(
    [
      File('test/harness/h7/e255bbd.json'),
      File('agent/test/harness/h7/e255bbd.json'),
    ].firstWhere((f) => f.existsSync()).readAsStringSync(),
  );
  const reasons = {
    'citation': 'invalidCitation',
    'report': 'invalidReport',
    'correct': 'targetChanged',
    'cancel': 'cancelled',
    'revoke': 'revoked',
  };
  for (final c in cases) {
    test('e255bbd 全量输入逐字节指纹与旧判定 $c', () async {
      expect(await playback(c), {
        ...golden[c == 'share' ? 'share' : 'private'],
        'result': reasons[c] ?? 'answer',
      });
    });
    test('裁去早期阅读和委派后 $c', () async {
      final row = await playback(
        c,
        view: ReplayView.lastTwo,
        inspect: (t, last) {
          final root = t.team.leader.id;
          final audit = t.auditFor(root);
          final auth = t.historyFor(root);
          expect(t.historyFor(root, after: 1, through: 2), [auth[1]]);
          expect(
            () => t.historyFor(root, through: auth.length + 1),
            throwsRangeError,
          );
          expect(audit['cursor'], auth.length);
          expect(observed(last, 'read'), isEmpty);
          expect(jsonEncode(last['history']), isNot(contains('SECRET')));
          expect(observed(last, 'wait').single['run'], 'r1');
          expect(jsonEncode(last), contains('别猜身份。'));
          expect(jsonEncode(last), contains('继续，保留分歧。'));
          expect(audit['reports'].map((r) => r['alias']).toList(), [
            'r2',
            'r1',
          ]);
          expect(audit['pins'], hasLength(3));
          expect(audit['pins'][0]['share'] != null, c == 'share');
          expect(
            audit['pins'][0]['digest'],
            digest(c == 'share' ? '两短一长，只有哥哥这么敲门。' : 'SECRET'),
          );
          final report = t.evidenceFor(root)['reports'];
          expect(report, hasLength(2));
          if (!reasons.containsKey(c)) {
            expect(report.map((r) => r['use']['adopt']).toList(), [
              false,
              true,
            ]);
            expect(report.map((r) => r['cited']).toList(), [false, true]);
          }
          for (final r in audit['reports']) {
            expect(
              jsonEncode(t.team.trace(r['run'])),
              isNot(contains('SECRET')),
            );
            expect(t.auditFor(r['run'])['pins'].single['version'], 'v4');
          }
          audit['aliases'].clear();
          auth[1].clear();
          expect(t.auditFor(root)['aliases'], isNotEmpty);
          expect(t.historyFor(root)[1], isNotEmpty);
          if (c == 'share') {
            final run = t.team.ledger.jobs.last['run'];
            expect(t.evidenceFor(run)['received'].single['ref'], 'ref-4');
          }
        },
      );
      expect(row['result'], reasons[c] ?? 'answer');
      expect(row['transfer'], c == 'share' ? 'granted' : 'privateMaterial');
      expect(row['consumed'], 2);
    });
  }
}
