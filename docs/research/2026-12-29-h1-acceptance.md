# H1 主创会话离线验收

2026-12-29 · [规格与验收断言](../spec/harness/H1.md) · [总体关系与实现边界](../architecture/novel-agent-harness.md#h1-隔离实现) · [输入与源码清单](runs/2026-12-29-h1/SHA256SUMS) · [七条逐事件记录](runs/2026-12-29-h1/door.jsonl)

基线 `81a28af0cd2e0d7b6c84d754384c26d32a0a93d8`，Dart 3.13.7，原锁文件。受测差异包括 Agent 内部主会话、工具与方法、仅模拟的决策适配器及测试。原模型库增加内部适配入口，包对外导出隐藏该类型。旧工作流、响应协议、共享契约、依赖、数据库格式和工作台未修改。实施计划和本次验收均已确认。版本仍为 0.3.0。

**离线工程验收通过，作者已确认验收。** 最终 Agent 与契约 448 项（含 H1 专项 38 项）、Flutter 152 项、Python 43 项，共 643 项通过。Dart 全仓分析无问题，14 个人工维护的改动源码与测试文件格式检查通过，版本检查通过。Web 构建成功，保留 S8.1 已记录的 CupertinoIcons 字体提示。详见[检查摘录](runs/2026-12-29-h1/checks.txt)。

## 观察怎样改变下一步

脚本题面 `door-v1`，策略 `h1-v1`，工作区 r42，目标 7，许可 1，截止第八章。固定时钟从 0 开始，期限 10,000 毫秒，最多 8 次决定、4 次本地工具操作，每次查询最多 4,096 个 UTF-16 单元。题面、引文、脚本和工具上限见 [door.dart](../../agent/test/harness/door.dart)。回放使用确定性引用，无随机种子。另有测试临时随机生成引用，要求该引用从实际观察进入后续输入和答复。

```mermaid
flowchart TD
    M["同一脚本决策器"] -->|只缩句| D["门响了。"]
    M -->|保留悬念| Q["读取第四章 v4 同一区间"]
    Q --> A["只有哥哥这么敲门"]
    Q --> B["大家平时都这么敲"]
    Q --> C["无可核原句"]
    A --> R["引用原句，提示弱化节奏"]
    B --> S["追加一次可见原句搜索"]
    S --> P["第三章脚步线索，引用两处证据"]
    C --> W["向作者提问，挂起"]
    Q -.收到后作者停止.-> X["不再派发"]
```

三个副本首轮的可见 JSON 完全一致。第四章版本号在各自独立的合成副本内固定，工具返回前决策器看不到引文和证据编号。第三章片段对三者都可见，只有第二个副本实际搜索。查询有缺口时不推断整本小说中不存在该事实。

| 轨迹 | 决策数 | 工具数 | 实际结果 |
| --- | ---: | ---: | --- |
| direct | 1 | 0 | 仅替换原选段，前缀表情和后文保留 |
| unique | 2 | 1 | 读第四章后提示泄底风险 |
| shared | 3 | 2 | 读第四章，再搜脚步，保留节奏并提示线索叠加 |
| gap | 2 | 1 | 请求补充原句，停止轮询 |
| stop | 1 | 1 | 收到观察后被停止，未产生下一次决定 |
| named | 2 | 2 | 作者点名有限视角，首轮已载入指定方法 |
| chosen | 3 | 2 | 脚本先申请伏笔回收，获取正文后再查证 |

七条记录均为脚本，重复请求与首次回执相同，新增事件与模型调用都为零。记录保留第几轮、第几个行动、第几次尝试、完整可见输入、观察、引用和返回状态。选段外内容只在宿主拼接的返回预览中出现。脚本运行未连接数据库。

## 独立反例与回归

- [模拟传输](../../agent/test/harness/transport_test.dart) 通过原参数解析与 Genkit 序列化。三次模拟发送依次只见目录、有限视角示例、第四章原句。三次输出上限均为 321，输入用量各 103、输出各 16，均为测试返回值。429 后显式重试，消息逐项一致，行动号不变，尝试号从 1 到 2。同请求回看无新增派发。多动作、额外写入字段、错类型、缺字段、未知工具、截断和原生工具响应均未执行操作。
- [权限与覆盖](../../agent/test/harness/tools_test.dart) 成对替换隐藏版本，完整事件保持一致。跨作、未采用、失效、未来章节和其他知情者的加载器设为一旦读取就报错。百章按版本只取第四章。先在方法示例、材料和观察中置入标记，再撤权，旧实例无法唤醒。重建后两次实际模拟请求及全部事件中均无标记，仍可读新的可见原句。没有搜索缓存、压缩笔记或共享历史。
- [控制与重放](../../agent/test/harness/door_test.dart) 在读取前、结果后、交付前分别注入停止、目标 8 与授权 2。另在实际发送前撤权，模拟客户端收到零请求。在途停止先返回终止状态，随后返回的模拟响应只补记用量。过期产物同号重放标记为历史。
- [旧数据保护](../../agent/test/harness/lifecycle_test.dart) 通过旧服务创建两部合成作品、正文、记忆、讨论、待审提案和回执。仅投影选段后生成预览并重放，前后整份内存库 JSON 相同。覆盖并发同号、同号换内容、零轮询、重复唤醒、普通补充、时限、次数和来源变化。
- 首次完整 Dart 回归有两项旧测试超时，分别为 [章节提取](../../agent/test/story_server_test.dart) 等待子进程 12 秒和[持续讨论](../../agent/test/library_discussion_server_test.dart) 等待子进程 10 秒。首轮为 444 项通过、2 项超时。后续增加历史重放与固定轨迹两项测试，强化惯用节奏分支。复跑时只降低测试并发，保留原超时与断言。早期本机 Dart 遥测目录写权限失败未计入测试。
- [S3 合成旧库](../../agent/tool/s3_upgrade.dart) 从未合并 WAL 开始，40 张旧表一致、两份备份可读、异常回滚与重开成功、旧写入端拒绝新格式。[S4 网关往返](../../viewer/tool/s4_roundtrip.dart) 验证两作品、两客户端、两轮讨论和双审，3 条绑定、5 次演示调用，无模型重启查回原候选，无新增调用。没有用真实库探测兼容性。

## 复跑

在仓库根目录、原依赖锁下运行。移除供应商及作品目录环境变量。新轨迹输出可直接与归档比较，无需覆盖旧文件。

```sh
unset DEEPSEEK_API_KEY DEEPSEEK_MODEL NOVEL_DATA_DIR NOVEL_SESSION_TOKEN S6_TRACE
shasum -a 256 -c docs/research/runs/2026-12-29-h1/SHA256SUMS
dart test agent/test/harness -r expanded
dart agent/test/harness/replay.dart | cmp - docs/research/runs/2026-12-29-h1/door.jsonl
dart analyze
dart run tool/version.dart --check
dart test agent/test packages/novel_contracts/test -j 2 -r expanded
python3 -B -m unittest discover -s tool/s5
dart run agent/tool/s3_upgrade.dart
dart run viewer/tool/s4_roundtrip.dart
(cd viewer && flutter test --no-pub -r expanded && flutter build web --no-pub --output=../.local/h1/web)
```

[旧 S5 复算](2026-12-29-s5-evaluation.md)会检查 Agent 源码指纹。以下命令从原提交导出只需的源码和合成资料，原档不改动。另核 S6 的 12 项冻结输入和 S8.1 的浏览器、性能记录。

```sh
mkdir -p .local
frozen=$(mktemp -d .local/h1-frozen.XXXXXXXX)
git archive 81a28af agent/lib agent/tool/s5_fixture.dart packages/novel_contracts/lib pubspec.lock tool/s5 docs/research/runs/2026-12-29-s5 | tar -xf - -C "$frozen"
python3 -B "$frozen/docs/research/runs/2026-12-29-s5/replay.py"
shasum -a 256 -c docs/research/runs/2026-12-29-s6/SHA256SUMS
python3 -B docs/research/runs/2026-12-29-s81/verify_browser.py
python3 -B docs/research/runs/2026-12-29-s81/perf/verify.py
```

S5 三批为 20、20、1 次模拟尝试，10、5、0 对可盲评。S6 清单全匹配。S8.1 两份浏览器记录与性能归档复算通过，本阶段未重新采集浏览器或千章性能数据。旧进程的恢复证据只适用于旧路径。H1 的请求去重局限在单个内存会话中，授权范围由可信测试端提供。没有执行真人盲评、真实模型选路或费用评测。H2 尚未启动。
