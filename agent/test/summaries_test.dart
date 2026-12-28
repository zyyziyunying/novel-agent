import 'dart:async';
import 'dart:io';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import 'support/library_commands.dart';
import 'support/library_server.dart';
import 'story_test.dart' show RecordingModel, plan;

class _Model extends RecordingModel {
  final requests = <(String, List<String>)>[];
  Completer<void>? gate;
  String? fail;
  @override
  Future<String> summarize(String kind, List<String> inputs) async {
    requests.add((kind, inputs));
    if (fail == kind) throw StateError('interrupted');
    if (gate != null) await gate!.future;
    return '摘要${requests.length}';
  }
}

void main() {
  const w = 'work-a';
  late Directory dir;
  late SqliteLibrary db;
  late LibraryService service;
  late _Model model;
  int sequence = 0;
  void open() {
    db = SqliteLibrary.open(Directory('${dir.path}/data'));
    service = LibraryService(db, model: model);
  }

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('s4-');
    model = _Model();
    open();
    await service.executeChange(createWork());
  });
  tearDown(() {
    db.close();
    dir.deleteSync(recursive: true);
  });
  Future<Json> act(String op, Json j) => service.executeChange(
    command(
      's4-${sequence++}',
      db.revision,
      op,
      j,
      target: CommandTarget.work(w),
    ),
  );
  Future<void> chapters(int count) async {
    for (var i = 1; i <= count; i++) {
      await act('createChapter', {'chapterId': 'c$i', 'title': '章节$i'});
      await act('saveChapter', {'chapterId': 'c$i', 'body': '正文$i'});
    }
  }

  Future<void> choose(Json j) async {
    await act('savePlan', j);
    await act('choosePlan', {'version': j['version']});
  }

  Json row(String id, [int n = 20]) => (db.story(w, n)['plans'] as List)
      .singleWhere((r) => r['plan']['version'] == id);
  Map<String, SummaryScope> tree([int? until]) =>
      SummaryScope.parse(db.summaries(w, until: until));
  Json request(String source, [String kind = 'summary']) => {
    'kind': kind,
    'work': w,
    'source': source,
    'until': null,
  };
  Future<void> build() async {
    for (final scope in tree().values) {
      if (!scope.ready) await db.derive(request(scope.source), model);
    }
  }

  final conflict = throwsA(
    isA<LibraryFailure>().having((e) => e.code, 'code', 'version_conflict'),
  );
  test('手动拆解、场景重排、移动目标与父级换版均保留历史，不虚构未写章', () async {
    await chapters(3);
    await choose({...plan('book', point: 'b', last: 20), 'level': 'book'});
    final volume = {
      ...plan('volume', point: 'v', last: 10),
      'level': 'volume',
      'parent': 'book',
    };
    await choose(volume);
    final chapter = {...plan('chapter', first: 8, last: 8), 'parent': 'volume'};
    await choose(chapter);
    Json card(String id, String point, int order) => {
      ...plan(id, point: point, first: 8, last: 8),
      'parent': 'chapter',
      'level': 'scene',
      'turn': '信是假的',
      'order': order,
    };
    await choose(card('s1', 'x', 2));
    await choose(card('s2', 'y', 1));
    expect(row('volume')['children'], ['chapter']);
    expect(row('chapter')['children'], ['s2', 's1']);
    await choose(card('s3', 'x', 1));
    await choose(card('s4', 'y', 2));
    expect(row('chapter')['children'], ['s3', 's4']);
    expect(row('s1')['status'], 'replaced');
    expect(row('s3')['currentParent'], 'chapter');
    await expectLater(
      act('savePlan', {...card('bad', 'z', 1), 'parent': 'book'}),
      throwsFormatException,
    );
    await expectLater(
      act('savePlan', {...chapter, 'version': 'cycle', 'parent': 's3'}),
      throwsFormatException,
    );
    await expectLater(
      act('savePlan', {...chapter, 'version': 'out', 'first': 11, 'last': 11}),
      throwsFormatException,
    );
    expect(db.story(w, 8)['node'], isNull);
    expect(tree().values.last.last, 3);
    expect(tree().values.where((s) => s.kind == 'chapter'), hasLength(3));
    expect((await db.load()).works.single.chapters, hasLength(3));
    await build();
    final before = tree().keys.toList();
    await choose({...volume, 'version': 'v2', 'title': '查明真相'});
    expect(row('chapter')['parentChanged'], true);
    expect(row('chapter')['status'], 'selected');
    expect(row('v2')['children'], ['chapter']);
    await choose({
      ...plan('ten', point: 'delay', first: 10, last: 10),
      'parent': 'v2',
    });
    await choose({
      ...plan('eleven', point: 'delay', first: 11, last: 11),
      'parent': 'book',
    });
    expect(row('ten')['status'], 'replaced');
    expect(row('v2')['children'], ['chapter']);
    expect(row('book')['children'], ['v2', 'eleven']);
    expect(tree().keys, before);
    expect(model.calls, isEmpty);
    expect(model.requests, hasLength(before.length));
  });
  test('上级按结果核对，一个事件贡献两个目标，归档不抹去缺项', () async {
    await choose({
      ...plan('book', point: 'b', outcomes: ['正文1', '揭名']),
      'level': 'book',
    });
    await choose({
      ...plan('chapter', outcomes: ['正文1']),
      'parent': 'book',
    });
    await chapters(1);
    await act('rebuildMemory', {});
    expect(row('book')['progress'], 'partial');
    expect(row('chapter')['progress'], 'complete');
    expect(row('book')['eventCount'], 1);
    expect(row('book')['missing'], ['揭名']);
    await act('archivePlan', {'version': 'book'});
    expect(row('book')['progress'], 'partial');
    expect(row('book')['missing'], ['揭名']);
  });
  test('20 章只重算受影响的三层，按时点截断，简介仅取作品摘要，旧候选不可保存', () async {
    await chapters(20);
    final revision = db.revision;
    await build();
    expect(db.revision, revision);
    expect(model.requests, hasLength(23));
    expect(model.requests.last.$2, ['摘要21', '摘要22']);
    expect(tree(3).values.last.last, 3);
    final old = tree().values.last.source;
    final preview = await db.derive(request(old, 'blurb'), model);
    expect(model.requests.last.$2, ['摘要23']);
    expect(db.summaries(w)['blurb'], isNull);
    await act('saveBlurb', {'source': old, 'text': preview['text']});
    expect(db.summaries(w)['blurb']['current'], true);
    model.requests.clear();
    await act('saveChapter', {'chapterId': 'c2', 'body': '新正文2'});
    expect(db.summaries(w)['blurb']['current'], false);
    expect(tree().values.where((s) => s.status == 'stale').map((s) => s.kind), [
      'chapter',
      'range',
      'book',
    ]);
    expect(model.requests, isEmpty);
    await expectLater(
      act('saveBlurb', {'source': old, 'text': '旧稿'}),
      conflict,
    );
    await expectLater(db.derive(request(old), model), conflict);
    await build();
    expect(model.requests.map((x) => x.$1), ['chapter', 'range', 'book']);
    expect(model.requests.first.$2, ['新正文2']);
    expect(model.requests.last.$2, ['摘要2', '摘要22']);
    final root = tree().values.last;
    expect((await db.derive(request(root.source), model))['reused'], true);
    expect(model.requests, hasLength(3));
    final leaf = tree().values.firstWhere((s) => s.first == 2);
    expect(db.body(w, leaf.chapter!, leaf.version!), '新正文2');
  });
  test('超过十章的卷递归汇总，中断重启复用叶节点，迟到结果丢弃', () async {
    await chapters(11);
    await choose({...plan('v', last: 11), 'level': 'volume'});
    final leaf = tree().values.first;
    model.gate = Completer<void>();
    final late = db.derive(request(leaf.source), model);
    await act('saveChapter', {'chapterId': 'c1', 'body': '改稿'});
    model.gate!.complete();
    await expectLater(late, conflict);
    model.fail = 'range';
    await expectLater(build(), throwsA(isA<LibraryFailure>()));
    db.close();
    open();
    model.fail = null;
    model.requests.clear();
    await build();
    expect(model.requests.map((x) => x.$1), [
      'range',
      'range',
      'volume',
      'book',
    ]);
    expect(model.requests.every((x) => x.$2.length <= 10), true);
  });
  test('资料简介只使用指定版本，生成无写入，手动发布元数据不调用模型', () async {
    await chapters(1);
    await service.executeChange(createLibrary(db.revision));
    await service.executeChange(saveDocument(db.revision, body: '只读本版本'));
    await service.executeChange(
      saveDocument(
        db.revision,
        requestId: 'other',
        documentId: 'other',
        body: '无关资料',
      ),
    );
    Future<void> adopt(String version) async {
      await act('setKnowledgeLinks', {
        'links': [
          LibraryLink(
            libraryId: 'library-a',
            versions: {'doc-a': version},
          ).toJson(),
        ],
      });
    }

    await adopt('v1');
    final rev = db.revision;
    final q = {
      'kind': 'document',
      'library': 'library-a',
      'document': 'doc-a',
      'version': 'v1',
    };
    await db.derive(q, model);
    expect(model.requests.single.$2, ['  雨夜设定  ', '只读本版本']);
    expect(db.revision, rev);
    final edit = saveDocument(
      rev,
      versionId: 'v2',
      previous: 'v1',
      body: '只读本版本',
    );
    await service.executeChange(
      command('edit', rev, 'saveDocument', {
        ...edit.payload,
        'version': {
          ...edit.payload['version'] as Json,
          'description': '手写',
          'tags': ['纸条'],
          'alwaysRead': true,
        },
      }, target: edit.target),
    );
    expect(model.requests, hasLength(1));
    expect(model.calls, isEmpty);
    expect((await db.load()).work(w).adoptedDocuments.single.versionId, 'v1');
    await adopt('v2');
    expect((await db.load()).work(w).adoptedDocuments.single.versionId, 'v2');
    await expectLater(
      db.derive({...q, 'version': 'missing'}, model),
      throwsA(isA<LibraryFailure>()),
    );
  });
  test('并发补建同一来源只调用一次，恢复原版命中缓存，超预算不发送', () async {
    await chapters(1);
    final first = tree().values.first;
    model.gate = Completer<void>();
    final a = db.derive(request(first.source), model);
    final b = db.derive(request(first.source), model);
    model.gate!.complete();
    expect((await a)['text'], (await b)['text']);
    expect(model.requests, hasLength(1));
    await act('saveChapter', {'chapterId': 'c1', 'body': '甲' * 16000});
    await expectLater(
      build(),
      throwsA(
        isA<LibraryFailure>().having((e) => e.code, 'code', 'input_budget'),
      ),
    );
    expect(model.requests, hasLength(1));
    await act('restoreVersion', {
      'chapterId': 'c1',
      'versionId': first.version,
    });
    expect(tree().values.first.ready, true);
    expect(model.requests, hasLength(1));
  });
  test('本地 HTTP 按节点补建并复用结果', () async {
    await chapters(1);
    db.close();
    final server = await LibraryAgentProcess.start(dir, fixture: true);
    try {
      final page = await server.request('/v3/summaries?work=$w');
      expect(page.$1, 200);
      for (final id in SummaryScope.parse(page.$2).keys) {
        final result = await server.request('/v3/derive', body: request(id));
        expect(result.$1, 200);
        expect(result.$2['reused'], false);
      }
      expect(
        (await server.request(
          '/v3/derive',
          body: request(page.$2['root']),
        )).$2['reused'],
        true,
      );
    } finally {
      await server.stop();
      open();
    }
  });
}
