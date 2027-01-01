// Only the original H7.5 host and fixtures are used in this process.
import 'dart:convert';
import 'dart:io';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';

import '../../h7/ferry.dart';

Future<void> main(List<String> args) async {
  if (args.isNotEmpty) throw const FormatException('offline only');
  final ticket = stdin.readLineSync()!;
  try {
    AuthorSite.fromTicket(ticket);
    throw StateError('accepted format 8 ticket');
  } on FormatException {
    // Format 7 must refuse the ticket before accessing the directory.
  }
  final plan = fileJson(
    Platform.script
        .resolve('../../../../../docs/research/runs/2026-12-31-h75/cases.json')
        .toFilePath(),
  );
  final Json branch = plan['branches'].singleWhere((b) => b['id'] == 'direct');
  final s = Ferry(plan, {}, branch)..open();
  try {
    check(s.sql.userVersion == 7 && s.site.ticket != ticket, 'legacy site');
    s.seed();
    await s.start('g');
    s.decide = (_) => s.search();
    await s.step();
    s.decide = (view) {
      final hit = s.testimony(view)!;
      check(hit['chapter'] == 2 && hit['version'] == 'v2', 'legacy source');
      return {
        'kind': 'replace',
        'text': plan['replacement'],
        'refs': [hit['ref']],
      };
    };
    await s.step();
    final Json draft = s.goal()['drafts'].single;
    check(
      draft['valid'] && draft['cited'].single['version'] == 'v2',
      'legacy draft',
    );
    stdout.writeln(
      jsonEncode({
        'rejectedTicket': true,
        'format': s.sql.userVersion,
        'phase': s.status()['phase'],
        'calls': s.inputs.length,
        'draft': draft['fragment'],
        'revision': s.db.revision,
      }),
    );
  } finally {
    s.db.close();
  }
}
