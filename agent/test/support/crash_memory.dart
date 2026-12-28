import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';

class CrashModel extends FixtureNovelModel implements ChapterExtractor {
  @override
  Future<List<Occurrence>> extractChapter(ChapterInput chapter) {
    if (chapter.number == 1) return Future.value([]);
    stdout.writeln('extracting-${chapter.number}');
    return Completer<List<Occurrence>>().future;
  }
}

Future<void> main(List<String> args) async {
  final service = LibraryService(
    SqliteLibrary.open(Directory(args[0])),
    model: CrashModel(),
  );
  unawaited(
    service.executeChange(LibraryCommand.fromJson(jsonDecode(args[1]))),
  );
  Timer.periodic(const Duration(seconds: 1), (_) {});
}
