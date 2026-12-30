import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';
import '../h4/transactions_test.dart' show seed, w;
import '../h4/crash_test.dart' show child;

void main() {
  for (final stage in ['start', 'cancel', 'retry', 'wake']) {
    test('受理 $stage 后强杀，保留对话和终态，用量只查账且备份可开', () async {
      final site = AuthorSite.create();
      final init = site.open();
      await seed(init);
      init.close();
      await child(site, stage, 'controls');
      var dispatch = 0;
      final db = site.open(
        fixture: (j) async {
          dispatch++;
          return {'kind': 'stop', 'text': '不应调用'};
        },
      );
      try {
        final goal = db.authorView(w)['goals'].single;
        expect(goal['drafts'], isEmpty);
        final sessions = goal['sessions'] as List;
        final original = sessions.last, log = original['log'];
        expect(original['state'], switch (stage) {
          'cancel' => 'cancelled',
          'retry' => 'superseded',
          _ => 'interrupted',
        });
        expect(log['attempts'], hasLength(stage == 'start' ? 0 : 1));
        expect(log['unknown'], ['cancel', 'retry'].contains(stage) ? 1 : 0);
        if (stage == 'retry') {
          expect(sessions.first['state'], 'interrupted');
          expect(sessions.first['log']['attempts'], isEmpty);
        }
        if (stage == 'wake') {
          expect(log['dialog'].first['text'], '要留什么？');
          expect(log['dialog'].last['author'], '保留节奏');
        }
        await db.author(
          AuthorRequest.fromJson({
            'op': stage,
            'id': stage == 'start' ? 'g' : 'control',
            'work': w,
            'revision': 7,
            if (stage == 'start') ...{
              'chapter': 'c2',
              'version': 'version-5',
              'start': 2,
              'end': 11,
              'text': '先问',
            } else ...{
              'root': 'g',
              'control': 1,
              'session': 'g',
              if (stage == 'wake') 'text': '保留节奏',
            },
          }),
        );
        expect(dispatch, 0);
        expect(db.authorView(w)['goals'].single, goal);
        expect(db.revision, 7);
      } finally {
        db.close();
      }
      final copy = site.backup().restore().open();
      try {
        expect(
          copy
              .authorView(w)['goals']
              .single['sessions']
              .last['log']['attempts'],
          hasLength(stage == 'start' ? 0 : 1),
        );
      } finally {
        copy.close();
      }
    });
  }
}
