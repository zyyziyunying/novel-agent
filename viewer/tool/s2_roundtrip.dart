import 'dart:io';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:novel_workbench/src/library_gateway.dart';
import '../../agent/test/support/library_commands.dart';
import '../../agent/test/support/library_server.dart';

Future<void> main() async {
  final root = Directory('.local/s2')..createSync(recursive: true);
  final dir = root.createTempSync('gateway-').absolute;
  final server = await LibraryAgentProcess.start(dir, fixture: true);
  final g = ScopedGateway(
    endpoint: Uri.parse('http://127.0.0.1:${server.port}'),
    token: server.token,
  );
  void check(bool b) {
    if (!b) throw StateError('roundtrip');
  }

  try {
    var current = await g.load();
    check(current.workspace.works.isEmpty);
    await g.execute(createWork());
    await g.execute(createLibrary());
    current = await g.execute(saveDocument(2));
    Future<void> act(String operation, Json payload) async {
      final rev = current.workspace.revision;
      current = await g.execute(
        command(
          'request-$rev',
          rev,
          operation,
          payload,
          target: CommandTarget.work('work-a'),
        ),
      );
    }

    await act('setKnowledgeLinks', {
      'links': [
        {
          'libraryId': 'library-a',
          'versions': {'doc-a': 'v1'},
        },
      ],
    });
    await act('createChapter', {'chapterId': 'c', 'title': '来信'});
    current = await g.watch('work-a', ['c']);
    await act('saveChapter', {'chapterId': 'c', 'body': '从前有座山。'});
    await act('rebuildMemory', {});
    check(current.details['work-a']!.memory != null);
    await act('proposeEdit', {
      'chapterId': 'c',
      'start': 0,
      'end': 2,
      'instruction': '雨天',
    });
    final id = current.workspace.works.single.proposals.single.proposal.id;
    final preview = await g.preview('work-a', id);
    final p = await g.proposal('work-a', id);
    check(
      p.body == preview.$2 &&
          preview.$1 == '从前有座山。' &&
          p.context['authorInstruction'] == '雨天',
    );
    await act('acceptProposal', {'proposalId': id});
    check(current.workspace.works.single.chapters.single.body == p.body);
    check((await g.proposal('work-a', id)).status == 'accepted');
    await act('restoreVersion', {'chapterId': 'c', 'versionId': 'version-6'});
    check(current.workspace.works.single.chapters.single.body == '从前有座山。');
    check(current.details['work-a']!.memory != null);
    await act('createDiscussion', {
      'id': 'talk',
      'title': '后续',
      'chapterId': 'c',
    });
    current = await g.execute(
      command(
        'discussion',
        current.workspace.revision,
        'sendDiscussionMessage',
        {'messageId': 'm', 'body': '写什么'},
        target: CommandTarget.discussion(
          workId: 'work-a',
          discussionId: 'talk',
        ),
      ),
    );
    check(
      current.workspace.works.single.discussions.single.turns.single.status ==
          'completed',
    );
    final source = DiscussionSource(
      workId: 'work-a',
      discussionId: 'talk',
      messageId: 'm',
    );
    final edit = discussionEditProposal(
      workspace: current.workspace,
      source: source,
      id: 'edit',
      chapterId: 'c',
      start: 0,
      end: 2,
      replacement: '昔日',
      preview: const TextVersion(id: 'version-6', body: '从前有座山。'),
    );
    check(!edit.proposal.context.containsKey('acceptedChapters'));
    await act('adoptDiscussionMessage', {
      'source': source.toJson(),
      'proposal': edit.toJson(),
    });
    await act('rejectProposal', {'proposalId': 'edit'});
    final history = await g.proposal('work-a', 'edit');
    check(
      history.status == 'rejected' &&
          history.context['acceptedChapters'].single['body'] == '从前有座山。',
    );
    stdout.writeln('v3 loopback passed at r${current.workspace.revision}');
  } finally {
    g.close();
    await server.stop();
    dir.deleteSync(recursive: true);
  }
}
