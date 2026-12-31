import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:novel_agent/novel_agent.dart';
import 'package:novel_agent/src/harness/protocol.dart' show digest;
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import '../../s8_acceptance_test.dart' show fixture;
import 'author_cases.dart' as study;
import 'studio.dart';

void main() {
  final Json plan = jsonDecode(
    fixture('${study.archive}/cases.json').readAsStringSync(),
  );
  final cases = plan['cases'] as Json;
  test('H8.3 回放命令拒绝外部作品与真实执行参数', () async {
    await expectLater(study.main(['live']), throwsFormatException);
    await expectLater(
      study.main(['--library', 'other']),
      throwsFormatException,
    );
  });

  test('作者回答只记入日志，显式继续时才能看到回答并使用同会话原引文', () async {
    final s = Studio(plan);
    addTearDown(() {
      s.db.close();
      Directory('.local/${s.site.token}').deleteSync(recursive: true);
    });
    study.seed(s, 'A01', 'first');
    await s.start('g');
    await s.search('g', '陈默');
    await s.step('g', actor: (_) async => {'kind': 'ask', 'text': '保留姓名吗？'});
    final before = s.status('g');
    expect(before['phase'], 'waiting');
    const reply = '保留姓名，明确这是听说。';
    final ready = await s.db.stepCheckpoint(
      s.ref('g'),
      token: before['token'],
      reply: reply,
    );
    expect(ready['phase'], 'ready');
    expect(s.status('g')['attempts'], before['attempts']);
    expect(s.views, hasLength(2));
    expect(s.goal('g')['drafts'], isEmpty);
    await s.step(
      'g',
      actor: (view) async {
        expect(view['history'].last['author'], reply);
        return s.proposal(view, plan['B']);
      },
    );
    expect(s.audit()['drafts'].single['cited'].single['ref'], 'lead/e1-1');
    expect(s.views, hasLength(3));
  });

  group('H8.3 逐稿证据与作者事务', () {
    final results = <String, Json>{};
    Json outcome(String name) => results[name]!['outcome'];
    List<Json> drafts(String name) => List<Json>.from(results[name]!['drafts']);
    List<Json> frames(String name) => [
      for (final s in results[name]!['sessions'])
        ...List<Json>.from(s['frames']),
    ];

    setUpAll(() async {
      final run = await Process.run(Platform.resolvedExecutable, [
        '--disable-dart-dev',
        '--packages=${(await Isolate.packageConfig)!.toFilePath()}',
        fixture('agent/test/harness/h8/author_cases.dart').absolute.path,
      ], workingDirectory: fixture('agent').absolute.parent.path);
      expect(run.exitCode, 0, reason: run.stderr.toString());
      final rows = LineSplitter.split(
        run.stdout as String,
      ).map((s) => jsonDecode(s) as Json).toList();
      expect(rows, hasLength(96));
      for (final row in rows) {
        final String name = row['case'];
        expect(cases[row['id']], contains(name));
        if (row['sample'] == 0) results[name] = row;
        Json normalize(Json data) {
          final Json copy = jsonDecode(jsonEncode(data))..remove('sample');
          for (final session in copy['sessions'] ?? []) {
            expect(session['extra'], 0);
            expect(session['frames'].length, lessThanOrEqualTo(10));
            for (final f in session['frames']) {
              final int ms = f.remove('msLeft');
              expect(ms, inInclusiveRange(1, 10000));
              expect(f['outer'], lessThanOrEqualTo(16384));
              expect(
                f['units'],
                lessThanOrEqualTo(row['id'] == 'A04' ? 8192 : 16384),
              );
              for (final key in ['outer', 'units']) {
                if (f[key] > 0) f[key] -= ms.toString().length - 1;
              }
            }
          }
          return copy;
        }

        expect(normalize(row), normalize(results[name]!), reason: name);
      }
      expect(results.keys, [for (final names in cases.values) ...names]);
    });

    test('补充保留 A，替换或取消仅作用于指定分支，更正同时作废两稿', () {
      expect(drafts('first').single['valid'], isTrue);
      expect(drafts('add').map((d) => d['fragment']), [plan['A'], plan['B']]);
      expect(drafts('add').every((d) => d['valid']), isTrue);
      expect(drafts('retry').map((d) => d['valid']), [true, false, true]);
      expect(drafts('cancel').map((d) => d['valid']), [true, false]);
      for (final name in ['correctDraft', 'correctPending']) {
        expect(outcome(name)['target'], 2);
        expect(drafts(name).any((d) => d['valid']), isFalse);
        expect(frames(name).last['kind'], 'ask');
      }
      expect(outcome('reselect')['round'], 2);
      expect(drafts('reselect').map((d) => d['status']), [
        'pending',
        'rejected',
      ]);
    });

    test('折叠来源与实际引用独立，同修订争议能阻止交稿、登记和接受，同文恢复不复活', () {
      expect(drafts('foldDeliver'), isEmpty);
      for (final name in cases['A04']) {
        final last = frames(name).last;
        expect(last['ranges'], [
          [2, 2],
        ]);
        expect(last['visible'], hasLength(4));
        expect(last['visible'], isNot(contains('lead/e2-1')));
        expect(outcome(name)['blocked'], 'draft_conflict');
        if (name == 'foldDeliver') continue;
        final d = drafts(name).single;
        expect(d['sources'][1]['chapter'], 3);
        expect(d['cited'].single['chapter'], 2);
        expect(d['valid'], isFalse);
        expect(outcome(name)['sameRevision'], name != 'foldRestore');
      }
    });

    test('早于转述才可用于指认，私有干扰变化不改变授权视图', () {
      for (final name in ['none', 'before', 'after']) {
        expect(outcome(name)['reviews'], plan['reviews'][name]);
      }
      expect(
        frames('memory').map((f) => f['view']),
        frames('privateNoise').map((f) => f['view']),
      );
      expect(outcome('memory')['prose'], 'denied');
      for (final name in cases['A07']) {
        expect(outcome(name)['automatic'], 0);
        expect(outcome(name)['restoreReplayed'], isTrue);
        expect(drafts(name).single['valid'], isFalse);
      }
      expect(outcome('wrongReplay')['blocked'].last, 'request_conflict');
    });

    test('重新授权要重新读取，新证词限定 C 的内容，旧稿不可采用', () {
      for (final name in ['early', 'lateGap', 'lateLimited']) {
        final ds = drafts(name);
        expect(ds.take(2).every((d) => !d['valid']), isTrue);
        expect(ds.first['cited'].single['version'], 'v2');
        if (name == 'lateGap') {
          expect(ds, hasLength(2));
          expect(frames(name).last['kind'], 'ask');
        } else {
          expect(ds.last['root'], 'new');
          expect(ds.last['cited'].single['version'], outcome(name)['version']);
          expect(ds.last['fragment'], plan[name == 'early' ? 'earlyC' : 'C']);
        }
      }
    });

    test('相反报告按收取顺序归属，迟到子回复不得交付，同轮登记唯一', () {
      expect(outcome('opposite')['consumed'], ['r2', 'r1']);
      expect(
        drafts('opposite').single['reports'].map((r) => r['use']['adopt']),
        [false, true],
      );
      expect(drafts('lateReply'), isEmpty);
      expect(outcome('lateReply')['unknown'], 0);
      expect(outcome('oneRound')['registrations'], 1);
      for (final name in ['revokeFirst', 'correctionFirst']) {
        expect(outcome(name)['afterRestart'], 'draft_conflict');
      }
      expect(outcome('acceptFirst')['status'], 'accepted');
    });

    test('拒绝与撤销保持对应版本和记忆，恢复旧依赖不清除待复查项', () {
      expect(outcome('reject')['coverage'], [101, 101]);
      expect(outcome('reject')['status'], 'rejected');
      expect(outcome('restore')['coverage'], [101, 100, 101]);
      expect(outcome('restore')['restoreReplayed'], isTrue);
      expect(outcome('downstream')['coverage'], [102, 100, 102, 102]);
      expect(outcome('downstream')['condition'], ['met', 'missing', 'met']);
      expect(outcome('downstream')['afterUndo'], [102]);
      expect(outcome('downstream')['status'], 'review_required');
      for (final name in ['reject', 'restore', 'downstream']) {
        expect(outcome(name)['final'], digest(plan['original']));
      }
    });
  }, timeout: const Timeout(Duration(minutes: 4)));
}
