import 'package:novel_contracts/novel_contracts.dart';
import 'protocol.dart';

/// Only the host supplies reviewed text. The decision contains a pin, never
/// code, a path, an arbitrary URL or a request for more capabilities.
final class Method {
  const Method(
    this.id,
    this.version,
    this.use,
    this.requires,
    this.checksum,
    this.read, {
    this.view = 'author',
    this.suggested = Tool.read,
  });
  factory Method.text(
    String id,
    String version,
    String use,
    String requires,
    String text, {
    Tool suggested = Tool.read,
  }) => Method(
    id,
    version,
    use,
    requires,
    digest(text),
    () => text,
    suggested: suggested,
  );
  final String id, version, use, requires, checksum, view;
  final String? Function() read;
  final Tool suggested;
  Json get pin => {'id': id, 'version': version, 'digest': checksum};
  Json describe(Set<Tool> allowed) => {
    ...pin,
    'use': use,
    'requires': requires,
    'view': view,
    if (allowed.contains(suggested)) 'suggested': suggested.name,
  };
}

final methods = List<Method>.unmodifiable([
  Method.text(
    '有限视角',
    '1',
    '检查人物是否越界知情',
    '观察者与叙事时点',
    '区分亲见、转述与猜测。逐句标出人物获得信息的途径，缺依据时只写当下可感知的动作。'
        '例：阿遥只听见瓷片碎裂，隔墙的她还不知道是谁松了手。',
    suggested: Tool.knowledge,
  ),
  Method.text(
    '伏笔回收',
    '1',
    '核对线索是否提前泄底',
    '前文原句与当前选段',
    '先找读者已经见过的细节，再核对这个细节是否唯一指向谜底。保留多种解释，必要时交给作者取舍。'
        '例：纸鹤折痕能唤起熟悉感，落款却会直接揭露来人。',
    suggested: Tool.search,
  ),
]);
