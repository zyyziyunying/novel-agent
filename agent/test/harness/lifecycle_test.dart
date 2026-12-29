import 'dart:async';
import 'dart:convert';
import 'package:novel_agent/novel_agent.dart'
    show FixtureNovelModel, InMemoryLibraryRepository, LibraryService;
import 'package:novel_agent/src/harness/harness.dart';
import 'package:novel_agent/src/harness/materials.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_agent/src/model.dart' show OfflineDecisionModel;
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';
import '../support/library_commands.dart';
import 'door.dart';
import 'transport_test.dart' show reply, prompt;

void main() {
  test('更正后原回执只能回看，同号不重新交付', () async {
    final h = scene();
    final result = await h.start();
    h.correct(8);
    expect(await h.start(), {
      'kind': 'historical',
      'reason': 'targetChanged',
      'receipt': result,
    });
    expect(h.trace.where((e) => e['kind'] == 'decide'), hasLength(2));
  });

  test('换题名、倒排工具、不提供预设，首轮决策与结果一致', () async {
    final a = scene();
    final b = scene(id: '陌生故事', allowed: Tool.values.reversed);
    expect((await a.start())['text'], (await b.start())['text']);
    expect(a.trace.map((e) => e['input']), b.trace.map((e) => e['input']));
    expect(
      a.trace.map((e) => e['decision']),
      b.trace.map((e) => e['decision']),
    );
  });

  test('并发同号合并，同号不同内容冲突，挂起不轮询，重复唤醒不执行第二次', () async {
    final sends = <Json>[];
    final h = scene(
      model: OfflineDecisionModel(
        work: 'book',
        respond: (wire) async {
          final input = prompt(wire);
          sends.add(input);
          return reply(
            input['history'].isEmpty
                ? say('ask', '要保留声音吗？')
                : say('answer', '保留声音'),
          );
        },
      ),
    );
    final pending = h.start();
    final duplicate = h.start();
    expect(() => h.start(key: 'overlap'), throwsStateError);
    expect((await pending)['kind'], 'ask');
    expect((await duplicate)['kind'], 'ask');
    expect((await h.supplement('note', '不要点名'))['active'], false);
    expect(() => h.supplement('note', '换内容'), throwsFormatException);
    expect(() => h.wake('note', '不要点名'), throwsFormatException);
    expect(sends, hasLength(1));
    final result = await h.wake('answer', '保留');
    result['text'] = '客户端修改';
    expect((await h.wake('answer', '保留'))['text'], '保留声音');
    expect(sends, hasLength(2));
    expect(sends.last['history'].map((e) => e['author']), [null, '不要点名', '保留']);
    expect(
      h.trace
          .where((e) => e['kind'] == 'decide')
          .map((e) => [e['turn'], e['action'], e['attempt']]),
      [
        [1, 1, 1],
        [2, 2, 1],
      ],
    );
  });

  test('交稿前到达的普通补充需再次决策，输入副本不能污染原稿', () async {
    late Harness h;
    var supplemented = false;
    h = scene(
      onEvent: (e) {
        if (e == 'review' && !supplemented) {
          supplemented = true;
          unawaited(h.supplement('s', '附上引文'));
        }
      },
      decide: (input) async {
        input['selection']['text'] = '注入';
        return say('answer', input['history'].isEmpty ? '旧回复' : '已收到补充');
      },
    );
    expect((await h.start())['text'], '已收到补充');
    expect(jsonEncode(h.trace), isNot(contains('注入')));
    expect(h.trace.where((e) => e['kind'] == 'decide'), hasLength(2));
  });

  test('到期可中断无响应决策，等待作者时过期也不会派发', () async {
    final pending = Completer<Json>();
    final h = scene(deadline: 15, decide: (_) => pending.future);
    expect((await h.start())['reason'], 'deadline');
    pending.complete(say('answer', '迟到'));
    var time = 0;
    final w = scene(
      clock: () => time,
      decide: (_) async => say('wait', '等待材料'),
    );
    expect((await w.start())['kind'], 'wait');
    time = 11000;
    expect((await w.wake('later', '继续'))['reason'], 'deadline');
    expect(w.trace.where((e) => e['kind'] == 'decide'), hasLength(1));
  });

  test('重复无进展、决策上限、工具上限与截止分别保留已得证据', () async {
    for (final reason in [
      'noProgress',
      'decisionLimit',
      'toolLimit',
      'deadline',
    ]) {
      var time = 0;
      final h = scene(
        steps: reason == 'decisionLimit' ? 1 : 3,
        tools: reason == 'toolLimit' ? 1 : 3,
        clock: () => time,
        onEvent: (kind) {
          if (reason == 'deadline' && kind == 'observed') time = 10001;
        },
        decide: (input) async =>
            input['history'].isEmpty || reason == 'noProgress'
            ? tool('read', input['catalog'].first)
            : tool('selection', {}),
      );
      expect((await h.start())['reason'], reason);
      expect(
        h.trace
            .singleWhere(
              (e) => e['kind'] == 'observed',
            )['observation']['matches']
            .single['quote'],
        unique,
      );
    }
  });

  test('决策器停止、关闭能力、选段失效、读取来源改版后均不可继续交付', () async {
    final stopped = scene(decide: (_) async => say('stop', '缺少依据'));
    expect((await stopped.start())['kind'], 'stop');
    for (final reason in ['disabled', 'selection', 'read']) {
      var current = true;
      final room = ReadingRoom('book', 8, [
        Passage(
          work: 'book',
          chapter: 4,
          version: 'v4',
          start: 0,
          end: unique.length,
          current: () => reason != 'read' || current,
          load: () => unique,
        ),
      ]);
      final h = scene(
        room: room,
        selectionCurrent: () => reason != 'selection' || current,
        enabled: () => reason != 'disabled' || current,
        onEvent: (e) {
          if (e == 'review') current = false;
        },
      );
      expect(
        (await h.start())['reason'],
        reason == 'disabled' ? 'disabled' : 'sourceChanged',
      );
    }
  });

  test('新会话取自合成库，只读试稿和回放保留两作正文、提案、记忆、讨论与旧回执', () async {
    final repo = InMemoryLibraryRepository();
    final service = LibraryService(repo, model: FixtureNovelModel());
    await service.execute(createWork(0, 'book'));
    await service.execute(createWork(1, 'other'));
    Future<Json> act(String op, Json payload) => service.execute(
      command(
        op,
        repo.workspace.revision,
        op,
        payload,
        target: CommandTarget.work('book'),
      ),
    );
    await act('createChapter', {'chapterId': 'c', 'title': '门口'});
    await act('saveChapter', {'chapterId': 'c', 'body': original});
    await act('rebuildMemory', {});
    await act('createDiscussion', {
      'id': 'talk',
      'title': '草稿',
      'chapterId': 'c',
    });
    await act('proposeEdit', {
      'chapterId': 'c',
      'start': 0,
      'end': 2,
      'instruction': '改天色',
    });
    final snapshot = jsonEncode(repo.workspace.toJson());
    final chapter = repo.workspace.work('book').chapters.single;
    final selection = Selection(
      'book',
      chapter.id,
      chapter.head,
      chapter.body,
      passage().start,
      passage().end,
    );
    final h = Harness(
      workspace: 'fixture',
      id: 'preview',
      goal: '只缩句',
      target: 7,
      permission: 1,
      selection: selection,
      room: ReadingRoom('book', 1, []),
      revision: repo.workspace.revision,
      now: () => 0,
      deadline: 10000,
      newReference: () => 'e1',
      decide: (_) async => say('replace', '门响了。'),
    );
    final result = await h.start();
    expect(result['preview'], '🌙夜深。门响了。阿澄屏住呼吸。');
    expect(await h.start(), result);
    expect(jsonEncode((await repo.load()).toJson()), snapshot);
    expect(
      () => Harness(
        workspace: 'fixture',
        id: 'other',
        revision: repo.workspace.revision,
        goal: goal,
        target: 1,
        permission: 1,
        selection: selection,
        room: ReadingRoom('other', 1, []),
        now: () => 0,
        deadline: 10000,
        newReference: () => 'e2',
        decide: doorPolicy,
      ),
      throwsFormatException,
    );
  });
}
