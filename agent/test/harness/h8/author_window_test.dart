import 'dart:async';
import 'dart:convert';

import 'package:novel_agent/src/harness/author_window.dart';
import 'package:novel_agent/src/harness/context_wire.dart';
import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_agent/src/harness/materials.dart';
import 'package:novel_agent/src/harness/protocol.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

const _quote = '林舟只听船夫提过陈默。🚣';
const _selection = <String, dynamic>{
  'chapter': 'c101',
  'version': 'v101',
  'start': 3,
  'end': 5,
  'text': '林舟',
};
const _stop = <String, dynamic>{'kind': 'stop', 'text': '停止'};
const _ask = <String, dynamic>{'kind': 'ask', 'text': '保留姓名吗？'};
const _draft = <String, dynamic>{
  'kind': 'replace',
  'text': '林舟只听过这个名字',
  'refs': ['lead/e1-1'],
};

Matcher _denied([String? reason]) => throwsA(
  reason == null
      ? isA<Denied>()
      : isA<Denied>().having((e) => e.reason, 'reason', reason),
);

Json _search([String term = '林舟']) => {
  'kind': 'tool',
  'name': 'search',
  'args': {'query': term},
};

Json _slice([String version = 'v2', String quote = _quote]) => {
  'chapter': 2,
  'version': version,
  'start': 12,
  'end': 12 + quote.length,
};

Json _read({
  String ref = 'lead/e1-1',
  String quote = _quote,
  String version = 'v2',
  String term = '林舟',
}) {
  final room = ReadingRoom('ferry', 101, [
    Passage(
      work: 'ferry',
      chapter: 2,
      version: version,
      start: 12,
      end: 12 + quote.length,
      load: () => quote,
    ),
  ]);
  return {
    'decision': _search(term),
    'observation': room.query(Tool.search, {'query': term}, () => ref, (_) {}),
  };
}

// Mirror the shape of a format-7 host callback. The input carries no
// authority: the separately supplied context determines the actual ceiling.
Json _view([List<Json> events = const []]) => {
  'goal': '按原文核实姓名。',
  'canEdit': true,
  'selection': {..._selection},
  'target': 1,
  'permission': 1,
  'policy': 'h7-offline',
  'until': 101,
  'tools': [Tool.read.description, Tool.search.description],
  'catalog': [_slice()],
  'history': events,
  'remaining': {
    'tools': 12 - events.length,
    'decisions': 10 - events.length,
    'readUnitsPerQuery': 4096,
    'time': 9999,
  },
};

Json _context({
  String session = 'g',
  List<String> grants = const ['edit', 'read'],
}) => {
  'root': 'g',
  'session': session,
  'target': 1,
  'permission': 1,
  'selection': jsonEncode(_selection),
  'instruction': '按原文核实姓名。',
  'grants': grants,
  'basis': {'library': 'site', 'work': 'ferry', 'number': 101},
  if (grants.contains('read'))
    'history': {
      'kind': 'prose',
      'work': 'ferry',
      'first': 2,
      'last': 2,
      'until': 100,
      'read': true,
      'share': false,
      'observer': null,
      'pins': [
        {..._slice(), 'id': 'c2', 'source': 'prose', 'digest': digest(_quote)},
      ],
    },
};

AuthorWindow _host({
  Json? context,
  String run = 'lead',
  int limit = 16384,
  bool Function()? live,
}) => AuthorWindow(
  context: context ?? _context(),
  run: run,
  current: live ?? () => true,
  limit: limit,
  permits: (x) => !jsonEncode(x).contains('私信暗号'),
);

Future<Json> _next(AuthorWindow host, int attempt, Json input, Json decision) =>
    host.decide(input, attempt: attempt, actor: (_) async => decision);

Future<Json> _never(Json _) async => fail('受阻输入不应交给脚本');

void main() {
  group('原始观察与运行身份', () {
    test('新观察只登记一次，保留原引用。已见观察与新读取分开计量', () async {
      final h = _host();
      final first = await _next(h, 1, _view(), _search());
      first['args']['query'] = '改动返回副本';
      final read = _read();
      await _next(h, 2, _view([read]), _ask);
      final history = [
        read,
        {'decision': _ask},
        {'author': '保留。'},
      ];
      final out = await h.decide(
        _view(history),
        attempt: 3,
        actor: (view) async {
          expect(view['history'], history);
          expect(view['scope'], {
            'kind': 'prose',
            'first': 2,
            'last': 2,
            'until': 100,
          });
          view['history'].clear();
          return _draft;
        },
      );
      expect(out, _draft);
      final source = h.dependencies['sources'].single;
      expect(source['ref'], 'lead/e1-1');
      expect(source['digest'], digest(_quote));
      expect(source.containsKey('quote'), isFalse);
      expect(h.frames.first['decision'], _search());
      expect(h.frames.map((r) => r['originalUnits']), [0, _quote.length, 0]);
      expect(h.frames.map((r) => r['hydratedUnits']), [0, 0, _quote.length]);
      expect(h.usage['attempts'], 0);
      await expectLater(
        h.decide(_view(history), attempt: 4, actor: _never),
        _denied(),
      );
    });

    test('有编辑权也不能提交空引用的查证稿，读过材料仍须给出出处', () async {
      for (final read in [false, true]) {
        final h = _host();
        if (read) await _next(h, 1, _view(), _search());
        await expectLater(
          _next(h, read ? 2 : 1, _view([if (read) _read()]), {
            ..._draft,
            'refs': [],
          }),
          _denied('evidenceGap'),
        );
        expect(h.frames.last['kind'], 'blocked');
        expect(h.frames.last.containsKey('decision'), isFalse);
      }
    });

    test('首帧不能预装旧会话的观察，完成过的另一会话不能借出引用', () async {
      final old = _host();
      await _next(old, 1, _view(), _search());
      await _next(old, 2, _view([_read()]), _draft);
      final fresh = _host(context: _context(session: 'new'));
      await expectLater(
        fresh.decide(_view([_read()]), attempt: 1, actor: _never),
        _denied('historyConflict'),
      );
      final blank = _host(context: _context(session: 'blank'));
      await expectLater(
        _next(blank, 1, _view(), _draft),
        _denied('evidenceGap'),
      );
      expect(blank.dependencies['branch'], isNot(old.dependencies['branch']));
    });

    test('增量只允许上一动作的完整结果，拒绝 H7 导航、改词、跳步或重复追加', () async {
      for (final history in <List<Json>>[
        [],
        [
          {'decision': _search()},
        ],
        [
          {
            'navigationOnly': {'rule': 'closed-reads-1', 'first': 1, 'last': 1},
          },
        ],
        [_read(term: '陈默')],
        [_read(), _read(ref: 'lead/e2-1')],
      ]) {
        final h = _host();
        await _next(h, 1, _view(), _search());
        await expectLater(
          h.decide(_view(history), attempt: 2, actor: _never),
          _denied('historyConflict'),
        );
      }
    });

    test('不能篡改已核实的前缀或回退到旧前缀', () async {
      for (final prefix in <List<Json>>[
        [],
        [_read(term: '陈默')],
      ]) {
        final h = _host();
        await _next(h, 1, _view(), _search());
        await _next(h, 2, _view([_read()]), _search('船夫'));
        await expectLater(
          h.decide(
            _view([...prefix, _read(term: '船夫', ref: 'lead/e2-1')]),
            attempt: 3,
            actor: _never,
          ),
          _denied('historyConflict'),
        );
      }
    });

    test('即使观察与扫描自洽，改版、同长换字、错误归属或伪造引用编号均被拒绝', () async {
      for (final event in [
        _read(version: 'v3'),
        _read(quote: _quote.replaceFirst('陈默', '陈澄')),
        _read(ref: 'r1/e1-1'),
        _read(ref: 'lead/e2-1'),
        _read(ref: 'lead/e1-99'),
      ]) {
        final h = _host();
        await _next(h, 1, _view(), _search());
        await expectLater(
          h.decide(_view([event]), attempt: 2, actor: _never),
          _denied('invalidCitation'),
        );
      }
    });

    test('重复尝试不应覆盖已完成的决定或更改原引用', () async {
      final h = _host();
      await _next(h, 1, _view(), _search());
      final snapshot = h.frames;
      await expectLater(
        h.decide(_view([_read()]), attempt: 1, actor: _never),
        _denied('historyConflict'),
      );
      expect(h.frames, snapshot);
    });
  });

  group('投影权限与边界', () {
    test('任务头不能带入其他目标、权限、选段、目录或私设范围', () async {
      for (final change in <Json>[
        {'target': 2},
        {'permission': 2},
        {'canEdit': false},
        {'scope': {}},
        {
          'selection': {..._selection, 'version': 'v-other'},
        },
        {
          'catalog': [_slice('v3')],
        },
      ]) {
        await expectLater(
          _host().decide(_view()..addAll(change), attempt: 1, actor: _never),
          _denied(),
        );
      }
    });

    test('无授权时不能用输入自行声明读写权', () async {
      final noRights = _context(grants: []);
      final empty = _view()
        ..remove('catalog')
        ..['canEdit'] = false
        ..['tools'] = [];
      await expectLater(
        _host(context: noRights).decide(
          {
            ...empty,
            'tools': [Tool.search.description],
          },
          attempt: 1,
          actor: _never,
        ),
        _denied('visibility'),
      );
      await expectLater(
        _next(_host(context: noRights), 1, empty, {..._draft, 'refs': []}),
        _denied('unauthorizedAction'),
      );
    });

    test('人物事实的视角取自历史授权头，事实来源本身无需另带视角', () async {
      const quote = '林舟只知道姓名。';
      final room = ReadingRoom('ferry', 101, [
        Passage(
          work: 'ferry',
          chapter: 2,
          version: 'fact-v2',
          start: 0,
          end: quote.length,
          load: () => quote,
          source: Source.fact,
          observer: '林舟',
        ),
      ], observer: '林舟');
      final query = _search('姓名')..['name'] = 'knowledge';
      final result = {
        'decision': query,
        'observation': room.query(
          Tool.knowledge,
          query['args'],
          () => 'lead/e1-1',
          (_) {},
        ),
      };
      Json view(List<Json> history) => _view(history)
        ..remove('catalog')
        ..['canEdit'] = false
        ..['observer'] = '林舟'
        ..['tools'] = [Tool.knowledge.description];
      AuthorWindow open(String owner) {
        final c = _context(grants: ['memory'])..['observer'] = '林舟';
        c['history'] = {
          'kind': 'memory',
          'work': 'ferry',
          'first': 2,
          'last': 2,
          'until': 100,
          'read': true,
          'share': false,
          'observer': owner,
          'pins': [
            {
              'chapter': 2,
              'version': 'fact-v2',
              'start': 0,
              'end': quote.length,
              'source': 'fact',
              'digest': digest(quote),
              'id': 'c2',
            },
          ],
        };
        return _host(context: c);
      }

      final allowed = open('林舟');
      await _next(allowed, 1, view([]), query);
      await _next(allowed, 2, view([result]), _stop);
      expect(allowed.dependencies['sources'].single['observer'], '林舟');
      await expectLater(
        open('船夫').decide(view([]), attempt: 1, actor: _never),
        _denied('invalidBinding'),
      );
      await expectLater(
        open('林舟').decide(
          view([])..['selection'] = {..._selection, 'version': 'old'},
          attempt: 1,
          actor: _never,
        ),
        _denied('invalidBinding'),
      );
    });

    test('独立初读不接收目录或查阅工具，也不能出稿或委派', () async {
      AuthorWindow reader() => _host(
        run: 'r1',
        context: _context(grants: ['read', 'delegate']),
      );
      final child = _view()
        ..remove('catalog')
        ..['canEdit'] = false
        ..['tools'] = []
        ..['goal'] = '独立阅读选段，报告直观感受。';
      await expectLater(
        _host(run: 'r1').decide(child, attempt: 3, actor: _never),
        _denied('invalidBinding'),
      );
      for (final change in <Json>[
        {'goal': '将主创之前读到的船夫证词转述一遍。'},
        {
          'catalog': [_slice()],
        },
        {
          'tools': [Tool.search.description],
        },
        {'observer': '林舟'},
        {
          'selection': {..._selection, 'text': '改写'},
        },
        {'collaboration': {}},
        {'canEdit': true},
      ]) {
        await expectLater(
          reader().decide({...child, ...change}, attempt: 3, actor: _never),
          _denied(),
        );
      }
      await expectLater(
        _next(reader(), 3, child, {..._draft, 'refs': []}),
        _denied('unauthorizedAction'),
      );
      await expectLater(
        reader().decide(
          child,
          attempt: 3,
          schedule: {
            'kind': 'delegate',
            'name': 'wait',
            'args': {'key': 'wait', 'run': 'r2'},
          },
        ),
        _denied('unauthorizedAction'),
      );
      final result = await reader().decide(
        child,
        attempt: 3,
        actor: (v) async {
          expect(v['scope']['kind'], 'none');
          return {
            'kind': 'report',
            'text': '仍有疑点。',
            'refs': [],
            'counterRefs': [],
            'gaps': [],
          };
        },
      );
      expect(result['kind'], 'report');
    });

    test('硬限使用完整生成报文的 UTF-16 长度，等于上限放行，少一个单元即停', () async {
      final wire = ContextWire.build(
        {
          ..._view(),
          'scope': {'kind': 'prose', 'first': 2, 'last': 2, 'until': 100},
        },
        Breakpoints.spaced,
        child: false,
      );
      await expectLater(
        _next(_host(limit: wire.units), 1, _view(), _stop),
        completes,
      );
      await expectLater(
        _host(limit: wire.units - 1).decide(_view(), attempt: 1, actor: _never),
        _denied('inputLimit'),
      );
      expect(() => _host(limit: 16385), _denied('inputLimit'));
      await expectLater(
        _host().decide(
          _view()..['goal'] = '越' * 16384,
          attempt: 1,
          actor: _never,
        ),
        _denied('inputLimit'),
      );
    });

    test('超时、耗尽和无效尝试均在脚本前阻断', () async {
      for (final key in ['time', 'decisions']) {
        final input = _view();
        input['remaining'][key] = 0;
        await expectLater(
          _host().decide(input, attempt: 1, actor: _never),
          _denied('exhausted'),
        );
      }
      for (final attempt in [0, 11]) {
        await expectLater(
          _host().decide(_view(), attempt: attempt, actor: _never),
          _denied('historyConflict'),
        );
      }
    });

    test('禁止暴露的内容不能由脚本答复送出', () async {
      await expectLater(
        _next(_host(), 1, _view(), {
          'kind': 'answer',
          'text': '私信暗号',
          'refs': [],
        }),
        _denied('visibility'),
      );
    });

    test('撤权后即使重新授权也不复用旧窗口', () async {
      var live = true;
      final h = _host(live: () => live);
      await _next(h, 1, _view(), _search());
      live = false;
      await expectLater(
        h.decide(_view([_read()]), attempt: 2, actor: _never),
        _denied('staleProjection'),
      );
      live = true;
      await expectLater(
        h.decide(_view([_read()]), attempt: 2, actor: _never),
        _denied('staleProjection'),
      );
    });

    test('同一窗口拒绝并发，作者更正后在途答复作废', () async {
      var live = true;
      final h = _host(live: () => live);
      final gate = Completer<Json>(), started = Completer<void>();
      final response = h.decide(
        _view(),
        attempt: 1,
        actor: (_) {
          started.complete();
          return gate.future;
        },
      );
      await started.future;
      await expectLater(
        h.decide(_view(), attempt: 2, actor: _never),
        _denied('busy'),
      );
      live = false;
      gate.complete(_search());
      await expectLater(response, _denied('staleProjection'));
      expect(h.frames.single['kind'], 'blocked');
      expect(h.frames.single.containsKey('decision'), isFalse);
    });
  });
}
