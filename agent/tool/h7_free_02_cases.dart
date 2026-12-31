// Registered only by the 02 offline driver, alongside the sealed 01 suite.
import 'dart:convert';
import 'dart:io';

import 'package:novel_agent/src/harness/ledger.dart';
import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import 'h7_free.dart' show Actor;

typedef Rehearsal = Future<Json> Function(Json plan, {Actor actor});

void register(String archive, Rehearsal exercise, Actor demo) {
  Json load(String path) => jsonDecode(File(path).readAsStringSync());
  final previous = archive.replaceFirst('free-02', 'free-01');
  final old = load('$previous/free.json');
  final receipts = load('$previous-results/receipts.json');
  Json plan() => load('$archive/free.json');

  test('隔离旧批次和新授权，禁止沿用旧清单、分区或改写提示', () async {
    expect(plan()['predecessor'], old['batch']);
    expect(plan()['stopOn'], old['stopOn']);
    expect(plan()['preflight'], old['preflight']);
    final badGuide = plan();
    badGuide['retrieval']['policy'] = old['retrieval']['policy'];
    final badKey = plan();
    badKey['tasks'][0]['partitions'] = old['tasks'][0]['partitions'];
    for (final p in [old, badGuide, badKey]) {
      await expectLater(exercise(p, actor: demo), throwsA(isA<Denied>()));
    }
  });

  test('每次正文与人物决策均可见字面检索约束，示例不透露题目线索', () async {
    final p = plan();
    final String guide = p['retrieval']['policy'];
    for (final term in [
      '一个非空',
      '连续字面词',
      '128 个 UTF-16 单元',
      '{"query":"白鹭"}',
      '未命中',
      '不重复',
      'scanned',
      'read',
      'ref',
    ]) {
      expect(guide, contains(term));
    }
    for (final term in ['陈默', '林舟', '船夫', '第2章', '听说', 'c101']) {
      expect(guide, isNot(contains(term)));
    }
    final seen = <String>[];
    final r = await exercise(
      p,
      actor: (run, v) async {
        if (v.containsKey('scope')) {
          seen.add(v['tools'].first['name']);
          expect(v['policy'], guide);
        } else {
          expect(jsonEncode(v), isNot(contains('白鹭')));
        }
        return demo(run, v);
      },
    );
    expect(r['complete'], true, reason: r['stopped']);
    expect(seen.where((x) => x == 'knowledge'), hasLength(3));
    expect(seen.where((x) => x == 'search'), hasLength(5));
    expect(
      [for (final o in r['outcomes'].take(3)) o['lookups'].single['count']],
      [5, 0, 1],
    );
  });

  test('重放旧七份决定，整句不拆词，141 单元仍在 T3 停批', () async {
    var cursor = 0;
    final r = await exercise(
      plan(),
      actor: (_, v) async => receipts['pairs'][cursor++]['decision'] as Json,
    );
    expect(cursor, 7);
    expect(r['stopped'], 'invalid');
    expect(r['outcomes'], receipts['outcomes']);
    expect(r['pairs'].last['id'], 'T3');
    expect(r['heldMicroUsd'], 0);
    expect(r['simulatedMicroUsd'], 7 * 2200);
    expect(r['actualMicroUsd'], 0);
  });

  for (final kind in ['search', 'knowledge']) {
    test('$kind 对 128、129 个 UTF-16 单元及空白词保持原判定', () async {
      const stop = {'kind': 'stop', 'text': '结束'};
      for (final term in ['${'🌊' * 63}陈默', '${'🌊' * 63}陈默甲', '   ']) {
        var tried = false;
        final r = await exercise(
          plan(),
          actor: (_, v) async {
            if (v['tools'].first['name'] != kind || tried) return stop;
            tried = true;
            return {
              'kind': 'tool',
              'name': kind,
              'args': {'query': term},
            };
          },
        );
        final allowed = term.length == 128;
        expect(tried, true);
        expect(r['complete'], allowed, reason: r['stopped']);
        expect(
          r['counts'],
          allowed
              ? 5
              : kind == 'search'
              ? 1
              : 3,
        );
        if (allowed) {
          expect(
            r['outcomes'][kind == 'search' ? 0 : 2]['lookups'].single['status'],
            'noMatch',
          );
        } else {
          expect(r['stopped'], isNotNull);
          expect(r['pairs'].last['id'], kind == 'search' ? 'T1' : 'T3');
        }
      }
    });
  }

  test('示例字面词无命中时由主创换词，仍须先定位再回读', () async {
    final r = await exercise(
      plan(),
      actor: (run, v) async {
        if (v['scope']?['first'] == 1 && v['observer'] == null) {
          final List history = v['history'];
          if (history.length <= 1) {
            return {
              'kind': 'tool',
              'name': 'search',
              'args': {'query': history.isEmpty ? '白鹭' : '陈默'},
            };
          }
        }
        return demo(run, v);
      },
    );
    expect(r['complete'], true, reason: r['stopped']);
    final o = r['outcomes'].first;
    expect(o['lookups'].map((x) => x['status']), ['noMatch', 'ok']);
    expect(o['read'].single['version'], 'v2');
    expect(o['refs'], ['e1']);
    expect(r['tools']['T1'], 3);
  });
}
