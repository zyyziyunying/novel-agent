part of 'replay.dart';

// Recreate the S6 seed without modifying its frozen test or using a
// caller-supplied library. The initial state and every wire must match S6.
Future<void> _seed(SqliteLibrary db) async {
  final service = LibraryService(db);
  Future<Json> act(String op, Json data) => service.executeChange(
    command(op, db.revision, op, data, target: CommandTarget.work(work)),
  );
  await service.executeChange(createWork());
  await service.executeChange(createLibrary(db.revision));
  final doc = saveDocument(db.revision, body: tide['setting']);
  await service.executeChange(
    command('rules', db.revision, 'saveDocument', {
      ...doc.payload,
      'version': {
        ...doc.payload['version'] as Json,
        'title': '潮声铺',
        'description': '借出声音的限制',
        'alwaysRead': false,
      },
    }, target: doc.target),
  );
  await service.executeChange(
    saveDocument(db.revision, documentId: 'other', body: forbidden),
  );
  await act('setKnowledgeLinks', {
    'links': [
      {
        'libraryId': 'library-a',
        'versions': {'doc-a': 'v1'},
      },
    ],
  });
  await act('createChapter', {'chapterId': 'c', 'title': '收据'});
  await act('saveChapter', {'chapterId': 'c', 'body': tide["original"]});
}

Future<Json> legacy(String name) async {
  final Json expected = frozen[name];
  final retry = name == 'B-retry';
  final t = Trial(retry ? 'tide-retry' : 'tide-edit', name[0], const Limits());
  var db = SqliteLibrary.open(t.root);
  final client = MockClient((request) async {
    final Json wire = jsonDecode(utf8.decode(request.bodyBytes));
    final input = prompt(wire);
    final index = t.calls.length;
    final role = expected['attempts'][index]['role'];
    final key = 's6/${index + 1}';
    t.db.reserve('parent', key, wire['messages'], wire['max_tokens']);
    final call = t.sent(wire, 'parent', role);
    final Json? result;
    if (input.containsKey('directory')) {
      result = {
        'keys': [
          jsonEncode(['library-a', 'doc-a', 'v1']),
        ],
      };
    } else if (input.containsKey('context')) {
      result = {'title': '收据', 'body': fragment};
    } else {
      same(input['candidate'], fragment);
      result = retry && index == 2 ? null : {'rows': []};
    }
    return t.respond(call, result);
  });
  LibraryService service() => LibraryService(
    db,
    model: DeepSeekNovelModel(
      apiKey: 'offline',
      client: client,
      onAttempt: (usage) {
        if (usage['attempt']['sent'] == true) {
          t.db.settle('parent', t.calls.last['id'], usage);
        }
      },
    ),
  );
  void reopen() {
    db.close();
    db = SqliteLibrary.open(t.root);
  }

  try {
    await _seed(db);
    final before = await db.load();
    same(digest(before.toJson()), expected['initial']);
    final Json request = expected['request'];
    Future<Json> flow(Json q) async => (await db.runWorkflow(
      WorkflowRequest.fromJson(q),
      service(),
    ))['runs'].single;
    Future<Json> direct() => service().executeChange(
      command(
        's6-edit',
        7,
        'proposeEdit',
        request['payload'],
        target: CommandTarget.work(work),
      ),
    );
    t.open({
      'root': 'parent',
      'request': request,
      'initial': expected['initial'],
    });
    try {
      if (name == 'A') {
        same((await direct())['reused'], false);
        t.total = t.clock.elapsedMicroseconds;
        reopen();
        same((await direct())['reused'], true);
      } else {
        var task = await flow(request);
        if (retry) {
          same(task['steps'].last['status'], 'failed');
          reopen();
          same(await flow(request), task);
          same(t.calls.length, 3);
          task = await flow({
            'work': work,
            'id': 's6-edit',
            'revision': db.revision,
            'kind': 'resume',
            'options': <String, dynamic>{},
          });
        }
        t.total = t.clock.elapsedMicroseconds;
        same(
          [for (final s in task['steps']) s['status']],
          ['completed', 'completed'],
        );
        reopen();
        same(await flow(request), task);
      }
      final after = await db.load();
      final w = after.work(work);
      same(
        w.chapters.single.toJson(),
        before.work(work).chapters.single.toJson(),
      );
      check(w.memories.isEmpty && after.revision == 8, 'unexpected write');
      final p = w.proposals.single.proposal;
      final String key = p.context['taskRequest'];
      final details = db.taskDetails(work, key);
      final Json snapshot = details['snapshot'];
      same(snapshot['id'], p.context['taskSnapshotId']);
      same(snapshot['reads'], expected['reads']);
      same(details['bindingId'], expected['binding']);
      final history = db.bindingDetails(
        details['bindingId'],
        work: work,
        inputs: true,
      );
      final attempts = history['attempts'] as List;
      same(attempts.length, t.calls.length);
      same(t.calls.length, expected['attempts'].length);
      for (final (i, a) in attempts.indexed) {
        final c = t.calls[i], wire = t.wires[c['id']]!;
        same(a['messages'], wire['messages']);
        same(a['role'], c['role']);
        if (a['role'] == 'style') {
          same(prompt(wire)['snapshot'], snapshot['id']);
          same(prompt(wire)['proposal'], p.id);
          // Preserve the preflight byte count.
          final String nonce = snapshot['id'];
          final stable = jsonEncode(wire).replaceAll(nonce, '<snapshot>');
          same(digest(jsonDecode(stable)), expected['attempts'][i]['wire']);
          t.wires[c['id']] = jsonDecode(
            jsonEncode(wire).replaceAll(nonce, '0' * nonce.length),
          );
        } else {
          same(digest(wire), expected['attempts'][i]['wire']);
        }
      }
      final result = {
        'proposal': p.id,
        'candidate': p.body,
        'status': p.status,
        'receipt': db.receipt(key)!.toJson(),
      };
      for (final k in result.keys) {
        same(result[k]!, expected[k]);
      }
      return t.finish(
        result,
        retry ? 'retry' : 'first',
        reused: retry ? 2 : 1,
        extra: {
          'reads': snapshot['reads'],
          'revision': [7, 8],
        },
      );
    } finally {
      t.db.close();
    }
  } finally {
    client.close();
    db.close();
  }
}
