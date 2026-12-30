import 'dart:convert';
import 'dart:io';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:sqlite3/sqlite3.dart';

import 'h4_lab.dart' show seedLab;

Future<void> main() async {
  final site = AuthorSite.create();
  late Database sql;
  final db = site.open(onOpen: (value) => sql = value);
  try {
    await seedLab(db);
    int size() {
      sql.execute('PRAGMA wal_checkpoint(TRUNCATE)');
      return File(
        '.local/${site.token}/${SqliteLibrary.fileName}',
      ).lengthSync();
    }

    final bytes = size();
    const work = 'door';
    final s = (await db.load()).work(work).chapters[1];
    final watch = Stopwatch()..start();
    final q = AuthorRequest.fromJson({
      'id': 'start',
      'work': work,
      'revision': db.revision,
      'op': 'start',
      'chapter': s.id,
      'version': s.head,
      'start': 5,
      'end': 14,
      'grants': ['read', 'edit', 'delegate', 'draft'],
      'text': '查证伏笔，写两版',
    });
    await db.author(q);
    final duration = watch.elapsedMicroseconds;
    final g = db.authorView(work)['goals'].single;
    final drafts = g['drafts'] as List;
    final proofSize = sql
        .select(
          'SELECT sum(length(CAST(o.content AS BLOB))) n FROM manuscripts m JOIN objects o ON o.hash=m.proof',
        )
        .single['n'];
    final log = g['sessions'].single['log'];
    final run = jsonDecode(
      sql.select('SELECT ticket FROM sessions').single['ticket'],
    ).first;
    final usage = File('.local/$run/events.sqlite').lengthSync();
    final growth = size() - bytes;
    final reg = AuthorRequest.fromJson({
      'id': 'register',
      'work': work,
      'revision': db.revision,
      'op': 'register',
      'root': 'start',
      'control': g['control'],
      'round': g['round'],
      'draft': drafts.last['id'],
    });
    final r = await db.author(reg);
    final service = LibraryService(db);
    final a = LibraryCommand(
      requestId: 'accept',
      expectedRevision: db.revision,
      target: CommandTarget.work(work),
      operation: 'acceptProposal',
      payload: {'proposalId': r['proposal']},
    );
    await service.executeChange(a);
    final rev = db.revision;
    await db.author(q);
    await db.author(reg);
    await service.executeChange(a);
    if (rev != db.revision ||
        drafts.length != 2 ||
        db.authorView(work)['goals'].single['sessions'].length != 1) {
      throw StateError('重放不一致');
    }
    print(
      jsonEncode({
        'format': sql.userVersion,
        'original': s.body,
        'result': (await db.load()).work(work).chapters[1].body,
        'drafts': drafts,
        'attempts': log['attempts'],
        'known': log['known'],
        'unknown': log['unknown'],
        'actions': log['actions'],
        'elapsedUs': duration,
        'proofBytes': proofSize,
        'dbGrowth': growth,
        'ledgerBytes': usage,
        'initial': q.data['revision'],
        'registration': r['committed'],
        'accepted': rev,
        'replayed': db.revision,
      }),
    );
  } finally {
    db.close();
  }
}
