import 'dart:convert';
import 'dart:io';

import 'package:novel_contracts/novel_contracts.dart';
import 'package:test/test.dart';

import '../../s8_acceptance_test.dart' show fixture;

const _archive = 'docs/research/runs/2026-12-31-h85';
const _runner = 'agent/tool/h85.py';

Future<ProcessResult> _invoke(String script, List<String> args) => Process.run(
  'python3',
  ['-B', script, ...args],
  workingDirectory: fixture('agent').absolute.parent.path,
);

Future<List<Json>> _fresh(String mode) async {
  final result = await _invoke(_runner, [mode]);
  expect(result.exitCode, 0, reason: result.stderr.toString());
  final rows = const LineSplitter()
      .convert(result.stdout as String)
      .map((line) => jsonDecode(line) as Json)
      .toList();
  expect(
    rows,
    fixture('$_archive/$mode.jsonl').readAsLinesSync().map(jsonDecode).toList(),
  );
  return rows;
}

void main() {
  test('H8.5 只接受指定离线样本，不接收模型、已有库、重投或解除占额参数', () async {
    for (final args in [
      <String>[],
      ['live'],
      ['h7', '--site'],
      ['h8', '--model'],
      ['exit', '--retry'],
      ['release'],
      ['story', '--endpoint'],
    ]) {
      final result = await _invoke(_runner, args);
      expect(result.exitCode, isNot(0));
      expect(result.stderr, contains('offline only'));
      expect(result.stdout, isEmpty);
    }
  });

  test('停用后拒绝新任务和恢复，账本只读，格式 7 独立交稿', () async {
    final row = (await _fresh('exit')).single;
    expect(row['enabled'], isFalse);
    expect(row['blocked'], {
      'start': 'draft_conflict',
      'recover': 'draft_conflict',
      'unknown': 'unknown',
      'step': 'draft_conflict',
      'reply': 'draft_conflict',
    });
    expect(row['after'], row['before']);
    expect(row['audit']['balance'], row['before']);
    expect(row['audit']['charge'], row['audit']['input'] + 4 * 2048);
    expect(row['after']['unknown'], 1);
    expect(row['unchanged'], isTrue);
    expect(row['legacy']['rejectedTicket'], isTrue);
    expect(row['legacy']['phase'], 'done');
    expect(row['automatic'], 0);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('沿用原题检查全部配对、贯穿样本和时间以外的轨迹证明', () async {
    for (final args in [
      ['verify', '--quick'],
      ['check_tampering'],
      ['test_paired'],
    ]) {
      final result = await _invoke(
        '$_archive/${args.first}.py',
        args.skip(1).toList(),
      );
      expect(result.exitCode, 0, reason: result.stderr.toString());
      expect(result.stdout, contains('PASS'));
    }
  }, timeout: const Timeout(Duration(minutes: 4)));

  group('同库跨版本、更正和审阅的贯穿演练', () {
    late List<Json> stories;
    setUpAll(() async {
      stories = await _fresh('story');
    });
    test('折叠重建、等待和手改后旧稿均不能套用', () {
      expect(stories, hasLength(15));
      for (final row in stories) {
        expect(row['automatic'], 0);
        expect(row['claims'].single['verifiedUnits'], 5 * 447);
        expect(row['claims'].single['verifiedFrames'], 6);
        expect(row['outcome']['old'], List.filled(4, 'draft_conflict'));
        expect(row['outcome']['memory']['privateHits'], 0);
        expect(row['outcome']['memory']['prose'], 'denied');
        expect(row['drafts'][0]['valid'], isFalse);
        expect(row['drafts'][1]['valid'], isFalse);
      }
    });
    test('晚到证词不能提前写入，接受再撤销保留第 102 章复查', () {
      for (final row in stories) {
        final String name = row['case'];
        final Json result = row['outcome'];
        if (name == 'lateAsk') {
          expect(result['phase'], 'waiting');
          expect(row['drafts'], hasLength(2));
          continue;
        }
        final Json draft = row['drafts'].last;
        expect(draft['session'], 'new');
        expect(
          draft['fragment'],
          name.startsWith('late') ? '林舟只说，那时信还封着' : '林舟只听船夫提过陈默的名字',
        );
        expect(
          result['status'],
          name.endsWith('Undo') ? 'accepted' : 'rejected',
        );
        expect(result['reviews'], name.endsWith('Undo') ? [102] : isEmpty);
      }
    });
  }, timeout: const Timeout(Duration(minutes: 4)));
}
