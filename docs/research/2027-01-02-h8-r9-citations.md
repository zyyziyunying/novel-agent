# H8-R9 查证答复引用

2027-01-02 · [范围](../spec/harness/H8.md#h8-r9-查证答复引用) · [查看路径](../architecture/novel-agent-harness.md#h8-r9-查证答复引用) · [R8 基线](2027-01-02-h8-r8-query.md)

**第十次审核的 P2 已修复，作者已确认 R9 通过离线验收。** 实现、测试与冻结证据见 `98b34a0`。H8 进入第十一次结项审核，尚未正式结项。

在第 101 章只查证、不要求改稿时，作者现在可以从答复核对实际引用的来源。

## 原例对照

作者问“林舟从哪里听说陈默？”主创查证后回答“林舟只听船夫提过陈默的名字”。分别把同一句证词放在两份合成作品的第 99 章和第 100 章。两次答复均引用 `lead/e1-1`。后一份作品从正文查证得到的 `view.cited` 如下，前一份则指向第 99 章的 `v99`。

```json
[{"ref":"lead/e1-1","chapter":100,"version":"v100","start":0,"end":16,"source":"prose"}]
```

[修复前](runs/2027-01-02-h8-r9/before.jsonl)与[修复后](runs/2027-01-02-h8-r9/after.jsonl)各列 16 组。宿主和离线服务分别核对两章、正文与记忆、答复与工作稿，各跑两轮。当场和重开后都要与本次实际命中位置一致，包含完整版本和区间。8 组答复均由无法定位变为匹配，8 组工作稿始终匹配。每组仅两次脚本决定，正式正文与作品修订不变。原例另行编译，未计入下方批次。

## 复验与改动

- [专项测试](../../agent/test/harness/h8/r9/citations.dart.in)在 R8 上因正文答复缺少定位而失败。在 R9 上[每轮 8 组](runs/2027-01-02-h8-r9/r9.jsonl)，三轮一致。覆盖正文、记忆、人物视角、历史授权、逆序引用且略去未引用命中、空引用、撤权和争议。争议解除后旧依据仍失效。
- [本次构建](runs/2027-01-02-h8-r9/build.json)共用内核 `c34840d73149`，12 批 267 条。沿用 R8 的 11 批 243 条逐批字节一致，含[第 101 章主线与八类分支](2027-01-02-h8-r6-finish.md#第-101-章的改稿结果)共 27 条。
- [运行时差异](../../agent/tool/h8r9/citations.patch)仅在隔离装配的 `resume.dart` 增加 6 行。复用已有检查和定位记录，不新增写入、查询步骤、权限或恢复机制。按 S3 的 20 个文件口径由 6,470 行增至 6,476 行。测试 173 行、装配和运行 83 行、复算 56 行，另计 312 行。
- 仅用新建合成库和脚本决定。未接入普通工作台、真实模型或已有作品。两项 P3 后移，历史冻结材料不变。

## 离线复现

从根目录运行。完整复跑在 `.local/` 新建目录。[复算器](runs/2027-01-02-h8-r9/verify.py)核验文件摘要、对照摘要、实际装配与各批结果。根目录及候选静态分析、候选格式和下列 19 项工程测试通过。

```sh
python3 -B agent/tool/h8r9.py analyze
python3 -B agent/tool/h8r9.py run
python3 -B docs/research/runs/2027-01-02-h8-r9/verify.py
dart analyze
dart test agent/test/harness/h8/r9_test.dart -j 1 -r expanded
dart test agent/test/harness/h8/r8_test.dart agent/test/harness/h8/r7_test.dart agent/test/harness/h8/r6_test.dart agent/test/harness/h8/r5_test.dart agent/test/harness/h8/integrated_test.dart -j 1 -r expanded
dart run tool/version.dart --check
```
