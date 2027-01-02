# Novel Agent Lab

面向小说作者的知识库与写作工作台。作者主导创作，Agent 辅助续写和改稿。采用 Flutter Web、Dart Agent、Genkit Dart 1.0.0 与 DeepSeek 插件。工作台使用版本 3 接口，支持多作品、独立知识库、资料版本采用和持续讨论。作者可先确定剧情关键点，逐章确认正文并建立记忆，改稿后核对受影响的已写章节与后续规划。

软件版本以 [VERSION](VERSION) 为准，当前为 **0.3.0**，本地发布提交由注释标签 `v0.3.0` 标识。版本规则见 [版本管理](docs/versioning.md)，变更与升级说明见 [CHANGELOG](CHANGELOG.md)，实现边界见 [S2 存储](docs/architecture.md#030-s2-历史与按需读写)、[S3 规划和章末记忆](docs/architecture/s3.md)、[S4 分层规划与摘要](docs/architecture/s4.md)、[S5 任务上下文](docs/architecture/s5.md)、[S6 双向影响](docs/architecture/s6.md) 和 [S7 多角色工作流](docs/architecture/s7.md)。

**开发分支升级提示**　0.4.0 S3 首次打开 0.3.0 数据目录时会自动把 SQLite 从格式 3 升到 4，包括演示模式和无密钥模式。请先停服、完整备份整个目录，并优先使用独立副本试跑。路径仍为 `store-v3/library.sqlite`。旧程序会拒绝打开升级后的库。详见[备份、迁移和失败恢复](docs/architecture/model-bindings.md#升级和恢复)。开发分支已接入[模型设置、参数预览和历史核对](#模型设置和调用记录)。

**小说版 Codex 隔离原型**　[H1–H8 计划](docs/spec/harness/README.md)已确认，[H7](docs/research/2026-12-31-h7-closeout.md) 和 [H8](docs/research/2027-01-02-h8-closeout.md) 已正式结项。H8 的验收范围为离线原型，保留单服务、单库和按完整步骤恢复的[简化架构](docs/architecture/novel-agent-harness.md#h8-结项架构)。普通工作台和已有作品未接入该原型。

[H1 主创循环](docs/spec/harness/H1.md#验收记录)在合成数据上支持直接交付、读取引文、按需加载方法与作者中止。根目录运行 `dart test agent/test/harness -r expanded`，或用 `dart agent/test/harness/replay.dart` 输出七条脚本轨迹。[H2 一层动态委派](docs/spec/harness/H2.md#验收记录)增加可选盲读、限定调查和授权试稿。运行 `dart test agent/test/harness/h2 -j 2 -r expanded`，或用 `dart agent/test/harness/h2/replay.dart` 输出五组轨迹。[H3 四路对照](docs/research/2026-12-29-h3-acceptance.md)可用 `dart agent/test/harness/h3/replay.dart --verify` 复算冻结记录，或用 `dart test agent/test/harness/h3 -j 1 -r expanded` 从头验证。普通工作台继续使用原入口，原型未接入作者库。见 [H4 作者事务验收](docs/research/2026-12-29-h4-acceptance.md)。

[H8-R2 第二轮补充修复](docs/research/2027-01-01-h8-r2-repair.md)验证派发前额度、取消子任务的请求号归属和停止后的历史回执。根目录运行 `python3 -B docs/research/runs/2027-01-01-h8-r2/verify.py` 只读复算补充验收与回归。H8-R2 已获作者验收。

[H8-R3 第三轮补充修复](docs/research/2027-01-01-h8-r3-repair.md)验证重选后的额度、已确定请求的回执和结算期限。根目录运行 `python3 -B docs/research/runs/2027-01-01-h8-r3/verify.py` 可只读复算 624 次对照、独立复审及原回归。H8-R3 已获作者验收。

[H8-R4 第四轮补充修复](docs/research/2027-01-02-h8-r4-repair.md)已获作者验收，修复、测试和冻结工件已本地提交为 `ab9f5db`。根目录运行 `python3 -B docs/research/runs/2027-01-02-h8-r4/verify.py` 可只读复算状态转换、复审旁证及回归。

[H8-R5 补充修复](docs/research/2027-01-02-h8-r5-repair.md)处理请求号冲突、历史选材和取消回执。根目录运行 `python3 -B docs/research/runs/2027-01-02-h8-r5/verify.py` 复算，附加 `--rerun` 在新建合成库复跑。作者已验收，证据见 `96b12c4`。

[H8-R6 轻量收尾](docs/research/2027-01-02-h8-r6-finish.md)在正式写入时复查请求号，已终止会话只供回看。运行 `python3 -B agent/tool/h8r6.py run` 在新建合成库执行九批离线验证，或用 `python3 -B docs/research/runs/2027-01-02-h8-r6/verify.py` 复算记录。作者已验收，证据见 `c8f105c`。

[H8-R7 三项修复](docs/research/2027-01-02-h8-r7-repair.md)处理争议记忆、已知用量和原样交稿。运行 `python3 -B agent/tool/h8r7.py run` 在新建合成库复跑，或用 `python3 -B docs/research/runs/2027-01-02-h8-r7/verify.py` 核对记录。作者已验收，证据见 `4a7092d`。

[H8-R8 普通记忆检索](docs/research/2027-01-02-h8-r8-query.md)处理主创等待期间新增的章节争议。运行 `python3 -B agent/tool/h8r8.py run` 在新建合成库复跑，或用 `python3 -B docs/research/runs/2027-01-02-h8-r8/verify.py` 核对记录。作者已验收，证据见 `176963f`。

[H8-R9 查证答复引用](docs/research/2027-01-02-h8-r9-citations.md)让作者能从答复核对来源位置。用 `python3 -B agent/tool/h8r9.py run` 在新建合成库复跑，或用 `python3 -B docs/research/runs/2027-01-02-h8-r9/verify.py` 核对记录。作者已验收，证据见 `98b34a0`。

[H8-S3 综合验收](docs/research/2027-01-02-h8-s3-integrated.md)使用同一份 S2 候选核对五项审核问题、连续改稿、恢复和作者事务。运行 `python3 -B docs/research/runs/2027-01-02-h8-s3/verify.py` 复算，附加 `--rerun` 在新建合成库完整重跑。作者已验收，测试与冻结证据见 `89b005d`。

[H8-S2 完整步骤恢复](docs/research/2027-01-02-h8-s2-resume.md)已在新建合成库通过作者离线验收，隔离实现与冻结证据见 `778f1cd`。根目录运行 `python3 -B docs/research/runs/2027-01-02-h8-s2/verify.py` 复算，附加 `--rerun` 重跑行为验证。用 `python3 -B agent/tool/h8_resume.py measure` 比较 S1 和 S2 的恢复成本。

[H8-S1 创作预算简化](docs/research/2027-01-02-h8-s1-simplification.md)已获作者离线验收，隔离实现与冻结证据见 `66dc4f5`。根目录运行 `python3 -B docs/research/runs/2027-01-02-h8-s1/verify.py` 复算记录，加 `--rerun` 重跑全部新样本。用 `python3 -B agent/tool/h8_creation.py smoke` 快速重跑其中 22 组。无作品路径或真实派发选项。

[H8-D1 主创决策、一层委派和按需加载方法](docs/research/2027-01-02-h8-d1-autonomy.md)已通过作者离线验收，原型、测试与冻结证据见 `5e6cd6b`。根目录运行 `python3 -B docs/research/runs/2027-01-02-h8-d1/verify.py` 可复算 612 次对照、复审旁证和 2,112 条兼容回归。

[H8-R1 结项前补充修复](docs/research/2027-01-01-h8-r1-repair.md)保留审核原始观察、修复前后各 99 次同题记录及独立回归。在仓库根目录运行 `python3 -B docs/research/runs/2027-01-01-h8-r1/verify.py` 只读复算。H8-R1 已获作者验收。

[H8.5 综合验收与退出](docs/research/2026-12-31-h85-acceptance.md)覆盖同题压力轨迹、作者事务、真实子进程中断和停用核账。根目录用 `python3 -B docs/research/runs/2026-12-31-h85/verify.py` 只读复算，另见[重新生成与核验](docs/research/2026-12-31-h85-acceptance.md#重新生成与核验)。H8.5 已获作者验收。实验入口只使用新建合成库与模拟决定。

[H8.4 长等待与显式恢复](docs/research/2026-12-31-h84-recovery.md)使用新建格式 8 合成库与格式 203 运行日志。在根目录用 `python3 -B docs/research/runs/2026-12-31-h84/verify.py --detail` 只读复算。用 `python3 -B agent/tool/h84.py cases` 运行 38 条功能分支各 3 次，`limits` 跑额度专项，`crash` 在独立子进程复跑强杀、真实等待和库锁对照。后者会终止本次新建的模拟子进程。详见[复跑条件](docs/research/2026-12-31-h84-recovery.md#复跑与退出)。

[H8.3 作者更正与工作稿一致性](docs/research/2026-12-31-h83-consistency.md)跟踪第 101 章从首稿、另拟、更正到重新授权、接受和撤销的全过程。根目录运行 `python3 -B docs/research/runs/2026-12-31-h83/verify.py --detail` 复算 12 组样本，运行 `dart run agent/test/harness/h8/author_cases.dart` 在新建合成库重新生成 96 行 JSONL。两者均离线执行。

[H8.2 证据保留、折叠与重新核验](docs/research/2026-12-31-h82-evidence.md)在独立入口比较完整报文用量与额外回读。根目录运行 `python3 -B docs/research/runs/2026-12-31-h82/verify.py` 只读复算，附加 `--detail` 查看同题前后差异。合成回放入口为 `dart run agent/tool/h8_projection.dart` 和 `dart run agent/test/harness/h8/evidence_cases.dart`。两者只在临时库运行并向标准输出写 JSONL。

[H8.1 持续创作离线基线](docs/research/2026-12-31-h81-baseline.md)对照直接观察和分步查证，另测第 101 章的作者控制。用 `python3 -B docs/research/runs/2026-12-31-h81/verify.py` 只读复算，附加 `--detail` 可看每条路径首次拒绝或完成时的报文构成。用 `dart test agent/test/harness/h8 -j 1 -r expanded` 运行定向测试。独立回放不增加会话额度，不调用真实模型。

[H7.1 长篇上下文基线](docs/research/2026-12-31-h71-baseline.md)可在根目录运行 `dart test agent/test/harness/h7 -j 1 -r expanded`，或用 `python3 -B docs/research/runs/2026-12-31-h71/verify.py` 复算已归档的投影差异和长轨迹指标。两者都使用合成数据，无需供应商密钥。

[H7.2 有界投影与稳定前缀](docs/research/2026-12-31-h72-bounded.md)可用 `python3 -B docs/research/runs/2026-12-31-h72/verify.py` 独立重建并检查归档报文。用 `dart run agent/tool/h7_bounded.dart` 重新生成逐轮离线指标。运行不访问供应商或已有作品。

[H7.3 远章与人物记忆](docs/research/2026-12-31-h73-retrieval.md)可运行 `python3 -B docs/research/runs/2026-12-31-h73/verify.py` 复算证据位置、版本和不可见干扰对照。用 `dart run agent/tool/h7_retrieval.dart` 在新建合成库重跑。历史范围只在隔离合成任务中显式授权，普通工作台未接入。

[H7.4 检查点与显式恢复](docs/research/2026-12-31-h74-recovery.md)可用 `python3 -B docs/research/runs/2026-12-31-h74/verify.py` 核对离线结果。执行 `dart run agent/test/harness/h7/restart.dart` 会在新建临时合成库中运行不中断对照，并在 16 个边界分别强杀专用子进程。此入口不打开已有作品。

[H7.5 端到端验收与退出](docs/research/2026-12-31-h75-acceptance.md)汇总《渡口来信》11 条分支和 108 组长轨迹。用 `python3 -B docs/research/runs/2026-12-31-h75/verify.py` 离线复算。用 `dart run agent/test/harness/h7/ferry.dart` 重跑合成事务，或用 `dart run agent/tool/h7_acceptance.dart` 重新测量规模矩阵。

[H7 自主任务 02](docs/research/2026-12-31-h7-free-02.md)在隔离副本中修订了字面检索说明。根目录运行 `python3 -B agent/tool/h7_free_02.py test` 执行模拟回归，也可将 `test` 换为 `plan`、`mock` 或 `review`。用 `python3 -B docs/research/runs/2026-12-31-h7-free-02/verify.py` 独立复算。[修订版实测](docs/research/2026-12-31-h7-free-02-results.md)四题已通过作者验收，保留修订后的检索工具说明。可用 `python3 -B docs/research/runs/2026-12-31-h7-free-02-results/verify.py` 只读复算。

[H7 自主任务 01](docs/research/2026-12-31-h7-free-01.md)的离线与真实执行入口分开。在仓库根目录运行 `dart run agent/tool/h7_free.dart plan` 重建冻结清单，`dart run agent/tool/h7_free.dart review` 查看模拟答复，`dart run agent/tool/h7_free.dart mock` 查看完整模拟轨迹。可用 `python3 -B docs/research/runs/2026-12-31-h7-free-01/verify.py` 独立复核报文和预算。[第二批实测在 T3 停止](docs/research/2026-12-31-h7-free-01-results.md)，可用 `python3 -B docs/research/runs/2026-12-31-h7-free-01-results/verify.py` 只读复算。

[H7 固定轨迹 01](docs/research/2026-12-31-h7-fixed-01.md)的离线入口与一次性真实执行入口分开。[第一批实测已通过验收](docs/research/2026-12-31-h7-fixed-01-results.md)，可用 `python3 -B docs/research/runs/2026-12-31-h7-fixed-01-results/verify.py` 只读复算。在根目录运行 `dart run agent/tool/h7_fixed.dart plan` 重建清单，`dart run agent/tool/h7_fixed.dart mock` 演练模拟回执，或用 `python3 -B docs/research/runs/2026-12-31-h7-fixed-01/verify.py` 独立复核两组六帧报文和预算。

<a id="h4-合成工作台"></a>

## H5 合成工作台

在仓库根目录运行 `dart agent/tool/h4_lab.dart`，另开终端运行 `cd viewer && flutter run -d web-server --web-hostname localhost --web-port 4300`。在工作台填写工具输出的第一行本机地址与第二行本次令牌。第三行是合成库重开票据，只在本机保管。停止服务后，可将票据作为同一工具的唯一参数重开，普通模型服务此时未配置。不要把令牌、票据写进文档或提交记录。

在《门口戏》的“门外”一章选中“门外响起两短一长。”，点击“主创工作稿”。默认只允许主创改稿。未保存的正文需先由作者处理。

- 取消勾选“主创改稿”，开启“查阅前章”，输入“查证伏笔，判断是否泄露身份，给出建议”。核对主创答复和引用。输入“先问”可试原会话回答。
- 开启“主创改稿”“查阅前章”“独立调查”“独立试稿”，输入“查证伏笔，写两版”。分别查看来源，选一份登记待审，再明确接受或拒绝。转授前章需要单独勾选。
- 以 `H5_DELAY_MS=1400 dart agent/tool/h4_lab.dart` 启动可观察在途控制。允许独立调查后输入“双盲读”，停止一个调查，查看另一份意见并回答主创。收紧权限请使用“补充并另拟”或“更正目标”。

[H5 操作边界](docs/spec/harness/H5.md)与[验收记录](docs/research/2026-12-30-h5-acceptance.md)。每次无参启动均新建格式 6 合成库，旧格式 5 票据不可用，不迁移旧库。只使用模拟回复，不读取供应商密钥、默认数据目录或真实作品。服务重启只核账与回看，不续跑原循环。无界面复跑沿用 `dart agent/tool/h4_replay.dart`。

## H6 离线演练

在仓库根目录运行。无参数时只打印两份计划。每次 `mock` 新建一批，标准输出是合成结果摘要，标准错误首行是本地复读票据。不要分享票据。下面用独立目录保存本次结果。

```sh
dart agent/tool/h6_trial.dart
mkdir -p .local
out=$(mktemp -d .local/h6-check-XXXXXX)
for batch in l0 l1; do
  dart agent/tool/h6_trial.dart mock "$batch" > "$out/$batch.json" 2> "$out/$batch.ticket"
  dart agent/tool/h6_trial.dart inspect < "$out/$batch.ticket" > "$out/$batch.check"
  cmp "$out/$batch.json" "$out/$batch.check"
done
dart test agent/test/harness/h6 -j 1 -r expanded
python3 -B docs/research/runs/2026-12-30-h6/verify.py
```

[H6 规格](docs/spec/harness/H6.md) · [归档验收](docs/research/2026-12-30-h6-acceptance.md) · [真实验证提案](docs/research/2026-12-30-live-validation-plan.md)。复读只能核账，不会重发。最后一条命令复算归档样本。该入口未接入供应商或作者库。

## OpenAI L1 主创决策

[第一批真实验证与盲评](docs/research/2026-12-30-openai-l1-evidence-01.md)已验收并提交为 `1d7cbff`，第二批暂缓。[第三、四批原试验](docs/research/2026-12-30-openai-l1-pair-preflight.md)未完成。[截断复盘和新版对照](docs/research/2026-12-30-openai-l1-pair-v2.md)已完成[真实双初读与基线归档](docs/research/2026-12-30-openai-l1-pair-v2-results.md)，阶段验收已获作者确认并提交为 `6b0ec02`。

[上下文管理与缓存离线对照](docs/research/2026-12-30-context-offline.md)只用公开合成题，对比默认快照与逐事件消息。[三模板补充对照](docs/research/2026-12-30-context-abc.md)另测显式缓存断点。对应冻结指纹请在 `2074283` 核对。新[Sol 三模板准备与安全审查](docs/research/2026-12-30-cache-preflight.md)已将三个模板的正式报文接入独立批次账本，默认不发送。[固定轨迹第一批](docs/research/2026-12-30-cache-fixed-01.md)已在 C 第四次生成时停止，01 仅保留查账和清单复核，查账使用 `cache-fixed-inspect`。[异常复盘与固定轨迹 02](docs/research/2026-12-30-cache-fixed-02.md)完成后，[02 实测](docs/research/2026-12-30-cache-fixed-02-results.md)在 A 首轮缓存回执校验时停止，已有账本只读复核使用 `cache-fixed02-inspect`。01 至 03 的派发均已退役。[03 回执兼容与固定轨迹](docs/research/2026-12-30-cache-fixed-03.md)获单独授权，[03 实测](docs/research/2026-12-30-cache-fixed-03-results.md)在 C 第二轮生成握手失败后停批。已有账本只读复核使用 `cache-fixed03-inspect`。[04 连接复用与 C 五轮方案](docs/research/2026-12-30-cache-fixed-04.md)经单独授权完成[04 实测](docs/research/2026-12-31-cache-fixed-04-results.md)，已有账本只读复核使用 `cache-fixed04-inspect`。固定轨迹 04 已验收并提交为 `0d4207e`，该批与旧三组自主派发入口已退役。请在该提交核对 04 冻结源码。

[第二批自主委派缓存验证](docs/research/2026-12-31-cache-free-02.md)只使用 C，已单独授权完成[实测与解盲](docs/research/2026-12-31-cache-free-02-results.md)。新增真实调用须另行授权。HTTPS 回环测试需支持 `req -addext` 的 OpenSSL。以下命令在当前仓库根目录离线运行，无需密钥。最后一条需本机已有解盲后的 V2 账本，只读复算。

```sh
dart agent/tool/context_lab.dart
dart agent/tool/context_abc.dart
dart agent/tool/openai_l1.dart cache-free02-plan | python3 -B docs/research/runs/2026-12-31-cache-free-02/verify.py
dart agent/tool/openai_l1.dart cache-free02-mock | python3 -B docs/research/runs/2026-12-31-cache-free-02/verify.py
python3 -B docs/research/runs/2026-12-30-cache-fixed-03-results/verify.py
python3 -B docs/research/runs/2026-12-31-cache-fixed-04-results/verify.py
python3 -B docs/research/runs/2026-12-31-cache-free-02-results/verify.py
dart test agent/test/l1 -j 1
dart agent/tool/openai_l1.dart pair-v2-metrics | python3 -B docs/research/runs/2026-12-30-context-offline/verify_metrics.py
```

历史 V2 清单绑定当时的源码指纹。以下两条命令请在 `6b0ec02` 的工作副本中执行。

```sh
dart agent/tool/openai_l1.dart pair-v2-plan | python3 -B docs/research/runs/2026-12-30-openai-l1-pair-v2/verify.py
dart agent/tool/openai_l1.dart pair-v2-mock | python3 -B docs/research/runs/2026-12-30-openai-l1-pair-v2/verify.py
```

无参仍列第一批计划，旧 `execute`、`pair-execute` 和 `pair-v2-execute` 已关闭，`inspect` 和 `pair-inspect` 分别只读第一批和旧双初读账本。`mock` 仍可模拟 H6 公开六题。第一批的[源码指纹与复算](docs/research/2026-12-30-openai-l1-preflight.md#离线复核)请在 `1d7cbff` 上执行。新清单与新账本独立，不改变工作台。

## OpenAI 同题短测

[试验边界与预算](docs/research/2026-12-30-openai-preflight.md) · [完整请求](docs/research/runs/2026-12-30-openai-preflight/plan.json)。[OpenAI 首批真实短题与盲评](docs/research/2026-12-30-openai-l0.md)已完成，DeepSeek 真实请求暂缓。仓库根目录可无密钥运行以下离线检查。

```sh
dart agent/tool/openai_l0.dart plan
dart agent/tool/openai_l0.dart band
dart test agent/test/openai -j 1 -r expanded
```

无参数与 `plan` 等价。`band` 只提示 DeepSeek 时段，在工作日候选高峰返回 `checkHoliday`，不会自动选择付费服务。真实批次需要单独批准，计数也会发送题面。完成后先用 `review` 匿名看两稿，再用 `inspect` 解盲与核账。普通工作台不读 OpenAI 凭证。

## DeepSeek L0 短题接入检查

从仓库根目录运行 `dart agent/tool/l0.dart plan` 离线生成两份冻结请求和本地审批标识。运行 `dart test agent/test/l0 -j 1 -r expanded` 在本机回环上验证传输和中断。已有批次仅用 `dart agent/tool/l0.dart inspect` 只读复核。以上操作无需供应商凭证。

[接入审查与执行提案](docs/research/2026-12-30-l0-readiness.md)限定本次短题的范围。真实执行须单独授权。不要将密钥、审批输入或本地账本提交到仓库。

## 本地运行

0.3.0 在 Flutter 3.47.8、Dart 3.13.7 与 macOS 系统 SQLite 3.54.0 上验证。Agent 需要本机 SQLite 动态库。Genkit 相关依赖固定为 1.0.0，根目录提交 `pubspec.lock`。

在仓库根目录安装依赖：

```sh
flutter pub get
```

终端一，在仓库根目录启动服务。无 API 密钥时仍可管理作品、保存已有正文与资料：

```sh
dart run agent/bin/novel_agent.dart
```

要演示首章起草、选段改稿与记忆闭环，显式启用固定演示模型：

```sh
dart run agent/bin/novel_agent.dart --fixture
```

终端二启动工作台：

```sh
cd viewer
flutter run -d web-server --web-hostname localhost --web-port 4300
```

打开 `http://localhost:4300`，填写 Agent 启动时显示的**工作台会话令牌**。Agent 地址默认 `http://127.0.0.1:4100`。令牌只保存在页面内存中，刷新页面后重新填写。

首次连接失败时可直接修改地址或令牌再试。Agent 重启导致令牌失效时，点击工作台顶部“连接设置”，填写当前 Agent 的新令牌；重连保留页面内正文、讨论和资料编辑草稿及待确认请求，无需刷新页面。资料保存失败时，错误提示固定显示在弹窗底部，也可从该处打开连接设置。

默认目录为 `.local/workbench-web-data`，可用 `NOVEL_DATA_DIR` 指定其他目录。首次启动 0.3.0 时，Agent 会把同目录的 `library-workspace.json` 校验、备份并导入 `store-v3/library.sqlite`。后续写入仅更新 SQLite。原 JSON 停留在迁移时点，请勿交替运行新旧版。没有格式 2 文件时创建空库，格式 1 的 `workspace.json` 仍由原型入口管理。

**从 0.2.0 升级时，请先停服并备份整个工作目录，再同步升级 Agent 和工作台。** 旧整书记忆保留供回看，缺少逐章证据时请在工作台补建记忆。新库有格式 2 备份且尚无新提交时，可在相同环境运行 `dart run agent/bin/novel_agent.dart --rollback-format2` 核验并归档新库，再用支持该快照的旧 Agent 启动。写入后拒绝自动回退。详见[迁移和验证步骤](docs/architecture.md#030-s2-历史与按需读写)。

真实 DeepSeek 模式：在终端一设置 `DEEPSEEK_API_KEY`，然后运行默认入口。默认模型为 `deepseek-flash`，通过 `DEEPSEEK_MODEL` 切换。供应商密钥仅在 Agent 中读取；本地配置放在 `.local/`。示例字段见 [.env.example](.env.example)，程序读取进程环境，不会自动加载该文件。

已在本机配置 `.local/deepseek.env` 时，可直接启动：

```sh
tool/run_deepseek.sh
```

该脚本与默认 Agent 入口统一使用 `.local/workbench-web-data`，可用 `NOVEL_DATA_DIR` 指定其他目录；启动 SQLite 服务，端口仍为 `4100`。格式 1 独立入口 `agent/bin/prototype_agent.dart` 保留用于原型回归，其默认目录仍为 `.local/novel-data`，不兼容当前工作台。两个入口共享目录锁；同时运行时指定不同目录与端口。

| 环境变量 | 默认值／用途 |
| --- | --- |
| `DEEPSEEK_API_KEY` | 真实模型必需；无密钥仍可运行非模型操作 |
| `DEEPSEEK_MODEL` | `deepseek-flash` |
| `NOVEL_AGENT_PORT` | `4100`，仅绑定本机回环地址 |
| `NOVEL_VIEWER_ORIGIN` | `http://localhost:4300`，精确匹配浏览器来源 |
| `NOVEL_DATA_DIR` | Agent 默认 `.local/workbench-web-data`；可指定其他目录 |

## 剧情规划与章末记忆

在写作助手中打开“剧情规划与记忆”。作品还没有正文时也可使用。窄屏从“知识库与写作助手”进入。

1. 在“章节规划”中新建关键点，填入目标章或区间、人物、前提及逐项预期结果。保存候选后展开并点击“选用此版”。调整或延后会建立新候选，旧意图仍可查。
2. 按计划起草或直接手写，接受提案或保存正文后点击“补建缺失记忆”。未配置模型仍可管理规划、保存正文和回看已有记忆。首次打开旧库时整书快照保留为历史，需显式补建逐章节点。
3. 在“实际事件”和“章末状态”中按章回看。点引文核对当时版本。客观事件逐字匹配时自动关联，其他结果可手工勾选或撤销，剩余未实现目标需在末章确认。未匹配不代表没有发生。
4. 中断后刷新查看已完成章数，从缺口继续。需要纠正提取结果时可选“从本章重新提取”，后续也会重新提取。手动保存与恢复原文仍由作者控制。

从根目录运行 `dart run viewer/tool/s3_roundtrip.dart` 可在隔离数据目录复验。升级前请停服并备份整个工作区，升级后保持 Agent 和工作台版本一致。

## 分层规划与摘要

- 在“剧情规划与记忆”中新建关键点。先选用上级，再手动拆解分卷、章节或场景。也可以直接建章节关键点。场景卡填写顺序和转折，改顺序时用“调整或延后”保存并选用新版。正文按章保存。
- 在“已选规划总览”中按起始章查看进度。展开关键点可查看上下级和缺少的结果。上级换版后核对受影响的子项，再决定是否调整。
- 打开“分层摘要与作品简介”，选择截止章和范围。展开待补建列表，确认后按需补建。点击下层条目可一直查到原文版本。失败后刷新并继续即可。查看完整作品的有效摘要时可生成并预览读者简介。
- 在知识库编辑已有资料，点击“从已保存版本生成简介（不含草稿）”。接受后可继续修改，保存新版后仍需在作品中明确采用。拒绝候选保留原草稿。

## 任务上下文与来源

1. 在“剧情规划与记忆”中给未来规划填写“目标章前禁用词”，保存并选用。例如第 14 章才揭名，可将姓名设为禁用词。写到第 12 章时，通过“按人物与时点查询”检查人物认知，清空人物视角后可指定未来章号对照预期和前置结果。
2. 在起草或选段改写时，可填人物视角和本次禁止揭示的词。只使用已保存版本。遇到必读资料冲突时，先核对资料和采用版本。人名的别名、隐喻等要由作者另行标注和检查。
3. 在提案详情或“查看本轮引用与版本”中打开“查看实际输入与补读记录”。按步骤查看发送内容、片段位置、资料版本、预算与用量。历史任务没有快照时沿用原有记录。
4. 中断后重试原讨论可复用已固定的输入。更换依据后另开一轮。生成单份资料简介时可另填临时要求，未保存的资料草稿不会发送。

## 影响分析与复查

在写作助手打开“影响分析与复查”。例如林舟从信里知道姓名，后来向阿岚转述。若作者把拆信改成了明天的事，可以这样核对。

1. 在“事实与依赖”展开转述事件，指定“需要该事实”或“必须来自此处”。前者允许转述之前的独立证词，后者仍要求原信。逐条确认或拒绝候选，再核对本章依赖是否完整。
2. 保存改稿后，在“变化与复查”展开最近正文变化，查看差异与潜在影响。保存不调用模型。点“分析改动并补建记忆”后，按需提取和回放。另点“请模型深度分析”可查看模型意见、输入和用量。
3. 对照原文和依赖路径逐项处理。需要改稿时返回编辑器，保存、补建后再记录结论。保留原文也可以说明理由。确认一项不会清除其他复查。
4. 在“规划试算”选择候选版，查看铺垫和下游影响。“结束试算”保留原选版。“选用试算版本”仅切换规划。若要改变内容，在“剧情规划与记忆”先保存新候选。

## 模型设置和调用记录

1. 连接后从顶栏打开“模型设置”，窄屏点击调节图标。首次使用沿用 0.3.0 兼容方案。选择“复制方案”，修改名称和需要调整的角色，核对生效来源与“高级参数”。“保存新版本”不会自动启用。可先做版本对比，再明确启用或恢复旧版。
2. 只改一本书时，先核对当前作品，切到“本作品覆盖”。删除字段可恢复继承，清除整份作品覆盖不会修改工作区方案。两页同时保存时，后提交的一页需核对差异再保存。设置草稿仅在当前页面内保留，重连可恢复，刷新浏览器会丢失未保存内容。
3. 生成前打开“参数预览”，核对本次可能调用的角色、模式、预算和禁用原因。讨论可点“本轮深入推演 · 高”。点“使用本次设置”返回表单，再由作者发起调用。另存方案和启用是独立操作。预算按 token 计算，思考和最终回复共用输出上限。
4. 顶栏“模型调用记录”可分作品查看，未关联作品的资料单列。任务、提案、讨论、摘要及记忆节点也有来源入口。展开角色和尝试查看发送参数、耗时和已知用量。查看输入可能显示正文和资料，请注意屏幕隐私。历史缺失项保持未知。
5. 无密钥仍能管理设置、预览和回看。演示模式只生成固定示例。配置和预览不发模型请求。实际费用取决于供应商计费，详见[工作台架构与费用口径](docs/architecture/model-workbench.md)。

## 创作任务与进度

从写作助手打开“创作任务与进度”。任务按作品保存。可随时返回列表，重新打开查看步骤和结果。

1. 选择“只推演规划”，填写起始章号、章数（1–10）和要求。生成后可以先停在候选，展开任一条试算影响或选用。要调整内容或建立必要条件，请使用“剧情规划与记忆”和“影响分析与复查”。
2. 选择“起草下一章”，核对本章已选关键点，另填本章要求、视角和揭示限制。可勾选一致性、文笔、两者或都跳过。也可在已保存正文选中一段后使用“选段改稿与审查”。
3. 展开正文候选、审查意见和步骤记录，核对原句、依据与可得用量。已有写作快照的待处理提案可直接点“审查提案”。审查意见不会自动修改原稿。
4. 接受后点“转到补建与参数预览”，核对记忆角色后另行发起。手写后也可以单独选择“补建与核对”。查看模型提取和本地回放的章节，再按需要处理复查。
5. 多步任务受理后按原编号查询进度，关闭窗口不会取消任务。超时或重启后先刷新并打开原任务，确认已中断后再点“仅继续未完成步骤”。若确需改参数，点“换设置新建”。已完成步骤不会重复提交。若提示来源已变化，先核对新版本再发起新任务。演示模型仅用于验证流程。

## 体验闭环

1. 创建两部具名作品。点击“新建章节”（窄屏为章节选择旁的加号），填写标题后进入空白正文，手写并“保存正文”；无需模型。也可由模型起草第一章并接受提案。空白章节先填写保存，补建记忆后可起草下一章；作品 B 的正文与提案独立。
2. 在两部作品中交替编辑并切换，未保存草稿、选区与章节选择保留。页面刷新不恢复未保存草稿；已经保存的作品、名称与正文可在服务重启后读取。
3. 在已保存正文中选段改稿，查看前后全文与生成上下文后接受或拒绝。选段外内容由宿主保留，拒绝不会改变正文。
4. 改动旧章后，其他章节原文保留。补建记忆并处理待查项。记忆失效、存在空章或未决复查、选定的下一章缺少必要前提时，暂停起草和接受新章。
5. 从“历史版本”恢复正文；版本按本章历史显示为“第 1 版、第 2 版……”，恢复后保留原序号，继续保存追加新版本。手动创建时的空白正文为第 1 版。用对比按钮查看局部差异并展开全文。新库中重建过的记忆可在所有版本匹配时复用。迁入的旧记忆保留为历史，需显式补建。

保存或生成期间可以切换作品；响应、失败与重试始终属于发起作品，后台状态可点击返回查看。保存等待期间继续输入的正文仍保留。结果未知时刷新核对回执，或用原请求重试；有未确认结果时其他写入会被拒绝。刷新冲突保留草稿，作者可查看后放弃草稿并加载新版本。

点击顶部“管理知识库”，可独立创建／命名知识库、新增或编辑设定、参考和计划，并填写结构化原始来源。创建作品不是管理资料的前提；这些操作无需模型。选择作品后先关联知识库，再逐份采用最新版或在历史中选择指定版本；同一知识库可供多作品引用。发布新版会提示“有新版可采用”，各作品的旧引用保持不变。停止采用或取消关联保留资料历史。返回正文时，页面内草稿、选区和章节选择保留。

“历史提案”可查看已接受、已拒绝记录。点击“查看修改与上下文”后，先看差异，再按需“读取生成依据”核对资料身份、采用版本、写入者和原始来源；历史提案沿用生成时的清单。作品改用其他资料版本后，旧提案接受会提示冲突。资料更新、采用、参考或计划的新增都不直接改变正文或派生记忆。编辑冲突时保留草稿；作者可查看后明确放弃草稿并加载最新版。结果未知时用原请求重试或刷新确认回执。演示模型输出固定样稿，只用于交互验证。

资料编辑现在支持“资料简介（description）”“标签（TAG）”和“必读资料”。简介写明内容与适用场景，标签用逗号分隔；保存后在目标作品采用新版，设置才会用于该作品。写作和讨论先看目录，再加载选中全文；必读以及未填写简介的旧资料保持全文读取。提案上下文和讨论引用区可核对实际全文清单。兼容和读取范围见[架构说明](docs/architecture.md#资料目录与按需读取2026-10-15)；更新时同步重启 Agent 与工作台，回退旧版前保留数据备份。

点击顶部“持续讨论”，新建具名作品讨论或关联章节，连续发送问题并回看每轮记录。输入草稿按作品和讨论保留在当前页面；每轮可展开查看所用正文历史版本、资料身份、采用版本与来源。讨论建议不会自动改变正文、设定或记忆。

选择一条作者消息或助手回复，可“保存到知识库”，明确选择目标库与参考／设定／计划身份；保存后仍需在知识库中采用资料版本。也可“生成改稿提案”，选择同作品目标章，在原文中选中替换片段，编辑替换文本，再保存待接受提案；返回正文查看前后文与讨论来源，接受或拒绝。来源正文或采用资料变化时提示冲突，成果内容保持在表单中。

讨论失败或中断时，查看本轮状态并“重试本轮”；该操作使用原请求、原作者消息和原来源。来源已变化时发起新一轮讨论。结果未知时先刷新或重试原请求，pending 回执只表示作者消息已保存，不表示回复已完成；刷新确认 completed 后迟到网络失败不会重置状态。服务重启将未完成轮次标为 interrupted，等待显式重试。无模型时可回看已有讨论、创建讨论、保存成果或生成改稿提案，发送新一轮需配置模型。

## 本地 HTTP

[角色设置、预览与历史查询](docs/architecture/model-bindings.md#本地接口)已在开发分支的 v3 服务开放。保存方案和启用方案是两次独立操作。

会话令牌同时保护[工作台版本 3 接口](docs/architecture.md#030-s2-历史与按需读写)和以下兼容接口 `GET /libraryWorkspace` 与 `POST /libraryAction`。响应报告模型配置状态，模型是否配置不影响资料保存。作品和正文操作、资料协议及结果结构见 [架构说明](docs/architecture.md#m2-新格式持久化与启动)。

创建作品的例子；`$NOVEL_SESSION_TOKEN` 是本次启动的会话令牌：

```sh
curl http://127.0.0.1:4100/libraryAction \
  -H "Authorization: Bearer $NOVEL_SESSION_TOKEN" \
  -H 'Content-Type: application/json' \
  --data '{"data":{"apiVersion":2,"requestId":"create-first-work","expectedRevision":0,"target":{"kind":"catalog"},"operation":"createWork","payload":{"id":"first-work","title":"第一部作品"}}}'
```

资料服务支持创建／命名知识库以及追加资料版本，不调用模型。提交时使用当前 revision、明确目标、未使用的请求 ID；更新资料需匹配预期 head，并使用新版本 ID。结果未知时保留原请求，服务优先检查已提交回执。资料写入不自动采用到作品；`setKnowledgeLinks` 以作品为目标，提交完整关联库清单及各库的资料 ID → 版本 ID 映射（空映射仅关联）。版本必须存在；取消采用与关联也通过该操作提交。讨论与成果采用已开放；外部工具新增／更新资料、来源字段、冲突与原请求重试说明及可运行 JSON 示例见 [外部工具写入资料](docs/external-write.md)。外部保存后通过工作台顶部“刷新作品”查看资料与历史。

## 中文小说离线评测

开发分支提供 [S5 运行手册](tool/s5/README.md)和[可复算的三批模拟记录](docs/research/2026-12-29-s5-evaluation.md)。使用 Python 3.11 以上和现有 Dart 依赖。在仓库根目录执行，无需启动工作台、提供密钥或指定作者目录。

```sh
python3 -B tool/s5/evaluate.py plan
python3 -B tool/s5/evaluate.py run rehearsal
python3 -B tool/s5/evaluate.py report rehearsal
python3 -B -m unittest discover -s tool/s5 -v
```

每次新运行使用新编号。结果在 `.local/evaluations/rehearsal/report.md`。工具用固定虚构稿验证生成、评分、盲评和预算流程，不提供付费入口。正式评测与默认模型选择仍待确认。

[S6 旧架构对照](docs/research/2026-12-29-s6-baseline.md)复用《潮声铺》选段，比较单步命令、固定工作流和审查重试。根目录执行 `dart test agent/test/s6_roles_test.dart agent/test/s6_paths_test.dart -r expanded`，测试自建临时库，无需密钥或作者数据目录。

[S7 跨章与恢复回归](docs/research/2026-12-29-s7-recovery.md#复跑)复用《渡口来信》和《师父假死》，在临时库验证正文改写、记忆回放、规划切换和双审查中断后的恢复。

[S8.1 离线工程验收](docs/research/2026-12-29-s81-acceptance.md)记录真实工作台、历史版本、旧库保护、千章性能与进程重试。可在仓库根目录运行以下命令复核脱敏记录，无需启动服务或打开作品库。

```sh
python3 -B docs/research/runs/2026-12-29-s81/verify_browser.py
python3 -B docs/research/runs/2026-12-29-s81/perf/verify.py
```

## 验证

仓库根目录：

```sh
dart run tool/version.dart --check
dart analyze
dart test agent/test packages/novel_contracts/test
# 隔离演练，使用本地 v0.3.0 源码和合成数据
dart run agent/tool/s3_upgrade.dart
# 仅演示和无模型进程，使用全新临时目录
dart run viewer/tool/s4_roundtrip.dart
```

工作台目录：

```sh
flutter test --no-pub
flutter build web --no-pub
```

Agent／契约测试覆盖格式 2、持久化、无模型 HTTP、事务去重、多作品正文隔离、记忆与版本冲突，讨论三轮与失败重试、SIGKILL 后恢复及成果采用，以及格式 1 原型回归和 Genkit DeepSeek 模拟 HTTP。外部写入验收直接提交文档 JSON 示例，覆盖工具／原始来源、鉴权、版本冲突、失败恢复与重启复用。工作台测试覆盖单作品编辑行为、多作品切换与草稿、迟到响应、知识库管理、固定版本采用、来源展示、冲突编辑和窄屏交互，以及讨论三轮交互、切换输入、成果采用、待完成回执和迟到响应；外部写入后的刷新组件测试核对原目标、来源、选择与固定采用版本。

历史固定虚构样例的三项 [真实 DeepSeek 接口烟测](docs/research/2026-10-10-deepseek-live-smoke.md) 使用格式 1 原型；M7 已完成独立虚构样例的 [格式 2 三轮真实讨论烟测](docs/research/2026-10-13-deepseek-discussion-live-smoke.md)，并核对成果保存／明确采用、完成请求去重及无模型重启回看。工程测试、演示模式与真实接口结果分别记录；中文成稿质量与实际成本仍待正式评测。0.3.0 S8 另用虚构样本完成 [DeepSeek 规划、选材、起草、双审查与增量提取](docs/research/2026-12-28-s8-acceptance.md#s85-真实-deepseek-短样本)。

## 阅读入口

已完成 [0.3.0 S8 工程验收](docs/research/2026-12-28-s8-acceptance.md)。根目录运行 `python3 -B tool/s8/report.py` 可离线复核归档。升级前停服备份整个目录，首次打开旧库将修正[同一人物多件持有物的记忆](docs/architecture/s3.md)。

0.3.0 S1 已完成[正文存储原型对照](docs/research/2026-12-28-s1-storage.md)。从根目录执行 `python3 -B tool/s1/report.py docs/research/runs/2026-12-28-s1` 可复核归档，完整复跑见[实验命令](docs/research/2026-12-28-s1-storage.md#复核与重跑)。S2 正式存储可运行 `dart run viewer/tool/s2_roundtrip.dart` 核对本机 HTTP 链路，另见[基准与故障复跑](docs/architecture.md#s2-验证与复跑)。

| 文档 | 内容 |
| --- | --- |
| [SPEC.md](SPEC.md) | 跨版本约束、待决事项及[分阶段规格](docs/spec/0.3.0/README.md)入口 |
| [版本管理](docs/versioning.md) | 版本来源、检查与发布标签规则 |
| [CHANGELOG.md](CHANGELOG.md) | 已实现变更与版本基线 |
| [架构说明](docs/architecture.md) | 包边界、事务、契约与实现限制 |
| [外部工具写入资料](docs/external-write.md) | 本机鉴权 HTTP、新增／更新示例、来源、冲突与重试 |
| [小说 Agent 调研索引](docs/research/README.md) | 模型、写作评测与后续调研 |
| [InkOS 学习笔记](docs/references/inkos-learning.md) | 固定上游快照的机制与限制 |
| [AGENTS.md](AGENTS.md) | 执行规则 |
