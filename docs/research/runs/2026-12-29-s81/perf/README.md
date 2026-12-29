# S8.1 历史读写、异常恢复与百章验收

2026-12-29 · [验收条件](../../../../spec/0.4.0/S8.md#s81-离线工程检查点) · 受测提交 `7c9c7555cd8270c72c9a8d354517184966ed9542`，SQLite 格式 4。Apple M5 Pro、24 GiB、macOS 27.0.1、Dart 3.13.7、SQLite 3.54.0。只使用临时合成库和本机回环，子进程使用独立环境，无供应商请求。以下各项均通过。

## 历史与中断

按 [S1 协议](../../../../../tool/s1/protocol.json)生成每章 2,000 个中文字符、初版加十次改稿。复用 [历史工具](../../../../../agent/tool/s2_bench.dart)，每轮做 100 组回看、差异和保存，轮换首章、中间章和尾章以及初版、第 6 版和第 11 版。只在临时副本中增加一行，在计时结束、排序之前复制三组数组。共 3 档 × 3 轮 × 3 类 × 100 次 = 2,700 个操作样本，见 [trials.jsonl](trials.jsonl) 的 `samples`。每格依次为三轮 P95，单位毫秒。每轮每类独立取从小到大第 95 个样本。

| 章数 | 保存 | 回看 | 差异 |
| ---: | --- | --- | --- |
| 100 | 0.867 / 0.620 / 1.189 | 0.108 / 0.070 / 0.094 | 0.215 / 0.129 / 0.163 |
| 500 | 0.687 / 1.574 / 0.654 | 0.070 / 0.113 / 0.066 | 0.130 / 0.219 / 0.123 |
| 1,000 | 0.993 / 2.266 / 0.989 | 0.070 / 0.182 / 0.078 | 0.129 / 0.294 / 0.143 |
| 千章每轮上限 | 300 | 200 | 300 |

保存计入本地服务和回执，差异计入两次版本读取和文本比较。工具在压缩前后顺序和乱序核对原文、版本父链，并验证恢复第 1 版后再编辑会追加第 12 版，原第 11 版仍可读。该负载不含完整千章依赖图、HTTP、模型或浏览器。

[异常退出工具](../../../../../agent/tool/s2_crash.dart)另用 1,000 章初版库，在四个边界终止写入子进程。每处启动两个新 Dart 进程分别重试和再次重放原请求，八次均在 5,000 毫秒内。每次核对修订、正文、版本计数、回执、任务和外键，最终仅新增一版。详见 [crash.jsonl](crash.jsonl)。

| 强杀位置 | 首次恢复 ms | 再次重放 ms | 首次恢复行为 |
| --- | ---: | ---: | --- |
| 写入前 | 2514.400 | 2368.175 | 重新保存 |
| 事务中，插入回执前 | 2127.529 | 2114.656 | 回滚未提交内容后保存 |
| 已提交，无法收到答复 | 2084.525 | 2100.591 | 复用回执 |
| 已收到答复 | 2083.167 | 1985.935 | 复用回执 |

计时包含子进程启动、打开库、按原编号请求和退出，不包含父进程事后校验。进程强杀不能证明物理断电或存储损坏可恢复。

## 百章与局部操作

[旧版跑批](../../../../../tool/s8/baseline.py)从本地 `v0.2.0` 标签 `f48f07c` 导出只读源码。[当前跑批](../../../../../agent/tool/s8_bench.dart)使用演示模型、真实本机 HTTP 和 SQLite。两组每章使用相同的 2,000 字合成正文，写作、接受和更新记忆各一次。重复正文便于去重，比例不能外推到真实小说。

| 百章指标 | [0.2.0 复跑](v020.jsonl) | [当前复跑](current.jsonl) |
| --- | ---: | ---: |
| 正文 UTF-8 字节 | 600,000 | 600,000 |
| 未压缩完整工作区 JSON 字节 | 33,326,810 | 2,897,961 |
| 当前 SQLite 全部用户表逐行编码 JSON 字节 | 不适用 | 2,143,892 |
| 检查点后文件总字节 | 33,326,810 | 3,112,960 |
| 前章正文累计字符 | 9,900,000 | 79,200，只有章尾片段 |

完整投影比旧版下降 91.30%，逻辑表大小低于旧版基线 93.57%。100 份历史提案及 100 份记忆保留，重复内嵌的完整前章正文为 0。第 101 章仅新增一次提取。

在 101 章库重开并初始化耗时 0.878 毫秒，未清系统缓存。第 2 章选段改写只带 402 字，包含所选两字与后 400 字。首次补齐分层摘要共 115 次演示调用，此后生成简介只调一次。显式补建仅重提第 2 章，本地仍需核对后续 99 章。下表为单次 HTTP 至解码及校验的样本。WAL 长度变化不等于总写盘量。

| 操作 | 响应字节 | ms | WAL 增长字节 |
| --- | ---: | ---: | ---: |
| 读第 2 章指定版 | 6,101 | 0.964 | 0 |
| 查一份提案 | 14,999 | 0.739 | 0 |
| 查第 2 章末状态 | 806 | 0.532 | 0 |
| 更新一份资料简介 | 393 | 1.526 | 32,992 |
| 第 2 章改词保存 | 350 | 3.009 | 127,752 |
| 显式补建 | 381 | 59.049 | 2,793,360 |

单独复跑两个百章回归，2/2 通过。[局部读取测试](../../../../../agent/test/task_context_test.dart)把合成库中第 80 章和未选资料改为不可读，续写和第 2 章选段接受仍成功，保留选段外正文。[增量补建测试](../../../../../agent/test/story_test.dart)重启后追加第 101 章，重放同一请求复用回执，6 个时点的检查点状态与从头回放等价。

### 相比 0.3.0 增加的 536,502 字节

额外导出本地标签 `v0.3.0`（`28dc9d5`）和 `7c9c755` 隔离复跑，百章逻辑量与[上次验收](../../2026-12-28-s8/v030.jsonl)及本次主跑分别吻合。兼容投影大小相同，用户表逻辑量由 1,607,390 增至 2,143,892 字节（+33.38%）。旧库其余 39 张表逐行相同，`objects` 原有 500 个对象均保留。

| 增量来源 | 计数 | 逻辑字节 |
| --- | --- | ---: |
| `objects` 中新增的调用输入 | 298 个 | 299,755 |
| `objects` 中新增的请求、预览、选择结果 | 200、2、1 个 | 63,956 + 3,202 + 91 |
| `model_attempts` | 正文 100、资料选择 98、记忆 100 行 | 72,140 |
| `model_bindings` | 200 行 | 69,519 |
| `model_products` | 200 行 | 27,683 |
| 模型配置 | 1 行内置配置及 3 张空表 | 98 |
| 摘要与简介选择等 | 3 张空表 | 58 |

增加的 501 个对象共 367,004 字节，全部由[模型记录表](../../../../../agent/lib/src/model_store.dart)直接引用，按哈希去重后无遗漏和重复计数。主要增量来自调用记录及其输入。演示模型没有真实供应商报文，此处只量化合成库逻辑字节，无法推算真实付费调用成本。

[逐表明细](delta.json)中，表项记录行数与贡献字节，引用项依次记录非空引用数、唯一对象数和贡献字节。复核时沿用旧版跑批的 `git archive` 和包路径处理方式，各自额外导出 `agent/tool/s8_bench.dart`。两版该文件相同。在临时副本 `logical(sql)` 的 `return bytes(all);` 前插入以下一行后各自运行，临时数据留在隔离目录。

```dart
if (all['proposals']!.length == 100) File('tables.json').writeAsStringSync(jsonEncode(all));
```

逐表贡献按 `bytes({name: rows}) - 1` 计，求和再加 1 即完整 JSON 大小。对两份 `objects` 按哈希和内容排除所有旧行，按引用列归组新增行，每行计 `bytes(row) + 1`，含分隔逗号。两项都使用紧凑 JSON 的 UTF-8 长度。

## 复算和复跑

仓库根目录运行只读[复算脚本](verify.py)，无需 Dart 和模型。脚本核对原始样本数、中位数、P95、8 个恢复耗时、百章规模、追加章与改词后的提取范围，并将归档的逐表增量与两版总量对账。

```sh
python3 -B docs/research/runs/2026-12-29-s81/perf/verify.py
```

完整复跑先确认根目录已有依赖、[S1 的 Python 环境](../../../../architecture.md#s2-验证与复跑)和本地旧标签。将 `DART_SDK` 指向本机已安装的 Dart SDK 目录。两项定向回归复用本次 `dart test` 已生成的 3.13.7 测试快照。以下命令在独立新目录生成结果，保持原始归档不变。百章工具需要本机 127.0.0.1 临时端口。

```sh
set -eu
repo="$PWD"
sdk="${DART_SDK:?}/bin"
mkdir -p .local
stage=$(mktemp -d "$repo/.local/s81-perf.XXXXXX")
mkdir -p "$stage/.local/s2" "$stage/tool/s1" "$stage/home" "$stage/tmp"
cp tool/s1/protocol.json "$stage/tool/s1/"
s81_local() {
  env -i PATH="$sdk:/usr/bin:/bin:/opt/homebrew/bin" HOME="$stage/home" TMPDIR="$stage/tmp" "$@"
}
s81_local "$sdk/dart" --disable-dart-dev --packages="$repo/.dart_tool/package_config.json" \
  .dart_tool/pub/bin/test/test.dart-3.13.7.snapshot --reporter expanded --concurrency 1 \
  agent/test/task_context_test.dart agent/test/story_test.dart --name '百章续写|前 100 章只提取一次'
s81_local env PYTHONPATH=tool/s1 .local/s1-venv/bin/python -B -c 'from bench import chapters; import json; print(json.dumps(list(chapters(1000)),ensure_ascii=False))' > "$stage/.local/s2/texts.json"
sed "/^  for (final entry in samples.entries)/i\\
  result['samples'] = {for (final e in samples.entries) e.key: e.value.toList()};" agent/tool/s2_bench.dart > "$stage/s2_bench.dart"
(
  cd "$stage"
  s81_dart() {
    s81_local "$sdk/dart" --disable-dart-dev --packages="$repo/.dart_tool/package_config.json" "$1"
  }
  s81_dart "$stage/s2_bench.dart" > trials.jsonl
  s81_dart "$repo/agent/tool/s2_crash.dart" > crash.jsonl
  s81_dart "$repo/agent/tool/s8_bench.dart" > current.jsonl
)
sed "s|root = Path('.local/s8')|root = Path('$stage/.local/s8')|;s|\['dart', '--packages|['dart', '--disable-dart-dev', '--packages|" tool/s8/baseline.py > "$stage/baseline.py"
s81_local python3 -B "$stage/baseline.py" > "$stage/v020.jsonl"
python3 -B docs/research/runs/2026-12-29-s81/perf/verify.py "$stage"
```

首次本机回环绑定受限，获准使用本地端口后重新执行并通过。以上命令复跑主验收，不包含额外的逐表归因。复算只验证记录的一致性与门槛，实时性能和进程断点需完整复跑。
