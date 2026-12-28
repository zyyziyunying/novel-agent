# Novel Agent Lab

面向小说作者的知识库与写作工作台。作者主导创作，Agent 辅助续写和改稿。采用 Flutter Web、Dart Agent、Genkit Dart 1.0.0 与 DeepSeek 插件。开发版工作台使用版本 3 接口，支持多作品、独立知识库、资料版本采用与持续讨论；[外部工具写入流程](docs/external-write.md) 与 [M7 整体验收](docs/spec/0.2.0/M7.md) 已完成。

软件版本以 [VERSION](VERSION) 为准，当前为 0.2.0，已完成本地发布登记，发布提交由本地注释标签 `v0.2.0` 标识。版本规则见 [版本管理](docs/versioning.md)，变更及格式 1 的兼容影响见 [CHANGELOG](CHANGELOG.md)，实现边界见 [架构说明](docs/architecture.md#030-s2-历史与按需读写)。

## 本地运行

S2 在 Flutter 3.47.8、Dart 3.13.7 与 macOS 系统 SQLite 3.54.0 上验证。Agent 需要本机 SQLite 动态库。Genkit 相关依赖固定为 1.0.0，根目录提交 `pubspec.lock`。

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

默认目录为 `.local/workbench-web-data`，可用 `NOVEL_DATA_DIR` 指定其他目录。开发版首次启动会把同目录的 `library-workspace.json` 校验、备份并导入 `store-v3/library.sqlite`。后续写入仅更新 SQLite。原 JSON 停留在迁移时点，请勿交替运行新旧版。没有格式 2 文件时创建空库，格式 1 的 `workspace.json` 仍由原型入口管理。

试用时可先指定隔离目录。已有数据请先停服，备份整个目录。新库尚无写入时，可在相同环境运行 `dart run agent/bin/novel_agent.dart --rollback-format2` 核验并归档新库，再用支持该快照的旧 Agent 启动。写入后拒绝自动回退。详见[迁移和验证步骤](docs/architecture.md#030-s2-历史与按需读写)。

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

## 体验闭环

1. 创建两部具名作品。点击“新建章节”（窄屏为章节选择旁的加号），填写标题后进入空白正文，手写并“保存正文”；无需模型。也可由模型起草第一章并接受提案。空白章节先填写保存，重建记忆后可起草下一章；作品 B 的正文与提案独立。
2. 在两部作品中交替编辑并切换，未保存草稿、选区与章节选择保留。页面刷新不恢复未保存草稿；已经保存的作品、名称与正文可在服务重启后读取。
3. 在已保存正文中选段改稿，查看前后全文与生成上下文后接受或拒绝。选段外内容由宿主保留，拒绝不会改变正文。
4. 改动旧章后，后续章待作者复查，原文保留。修订或确认复查，再重建记忆；记忆失效或仍有待复查章节时不能续写。
5. 从“历史版本”恢复正文；版本按本章历史显示为“第 1 版、第 2 版……”，恢复后保留原序号，继续保存追加新版本。手动创建时的空白正文为第 1 版。用对比按钮查看局部差异并展开全文。新库中重建过的记忆可在所有版本匹配时复用。迁入的旧记忆保留为历史，需显式重建。

保存或生成期间可以切换作品；响应、失败与重试始终属于发起作品，后台状态可点击返回查看。保存等待期间继续输入的正文仍保留。结果未知时刷新核对回执，或用原请求重试；有未确认结果时其他写入会被拒绝。刷新冲突保留草稿，作者可查看后放弃草稿并加载新版本。

点击顶部“管理知识库”，可独立创建／命名知识库、新增或编辑设定、参考和计划，并填写结构化原始来源。创建作品不是管理资料的前提；这些操作无需模型。选择作品后先关联知识库，再逐份采用最新版或在历史中选择指定版本；同一知识库可供多作品引用。发布新版会提示“有新版可采用”，各作品的旧引用保持不变。停止采用或取消关联保留资料历史。返回正文时，页面内草稿、选区和章节选择保留。

“历史提案”可查看已接受、已拒绝记录。点击“查看修改与上下文”后，先看差异，再按需“读取生成依据”核对资料身份、采用版本、写入者和原始来源；历史提案沿用生成时的清单。作品改用其他资料版本后，旧提案接受会提示冲突。资料更新、采用、参考或计划的新增都不直接改变正文或派生记忆。编辑冲突时保留草稿；作者可查看后明确放弃草稿并加载最新版。结果未知时用原请求重试或刷新确认回执。演示模型输出固定样稿，只用于交互验证。

资料编辑现在支持“资料简介（description）”“标签（TAG）”和“必读资料”。简介写明内容与适用场景，标签用逗号分隔；保存后在目标作品采用新版，设置才会用于该作品。写作和讨论先看目录，再加载选中全文；必读以及未填写简介的旧资料保持全文读取。提案上下文和讨论引用区可核对实际全文清单。兼容和读取范围见[架构说明](docs/architecture.md#资料目录与按需读取2026-10-15)；更新时同步重启 Agent 与工作台，回退旧版前保留数据备份。

点击顶部“持续讨论”，新建具名作品讨论或关联章节，连续发送问题并回看每轮记录。输入草稿按作品和讨论保留在当前页面；每轮可展开查看所用正文历史版本、资料身份、采用版本与来源。讨论建议不会自动改变正文、设定或记忆。

选择一条作者消息或助手回复，可“保存到知识库”，明确选择目标库与参考／设定／计划身份；保存后仍需在知识库中采用资料版本。也可“生成改稿提案”，选择同作品目标章，在原文中选中替换片段，编辑替换文本，再保存待接受提案；返回正文查看前后文与讨论来源，接受或拒绝。来源正文或采用资料变化时提示冲突，成果内容保持在表单中。

讨论失败或中断时，查看本轮状态并“重试本轮”；该操作使用原请求、原作者消息和原来源。来源已变化时发起新一轮讨论。结果未知时先刷新或重试原请求，pending 回执只表示作者消息已保存，不表示回复已完成；刷新确认 completed 后迟到网络失败不会重置状态。服务重启将未完成轮次标为 interrupted，等待显式重试。无模型时可回看已有讨论、创建讨论、保存成果或生成改稿提案，发送新一轮需配置模型。

## 本地 HTTP

会话令牌同时保护[工作台版本 3 接口](docs/architecture.md#030-s2-历史与按需读写)和以下兼容接口 `GET /libraryWorkspace` 与 `POST /libraryAction`。响应报告模型配置状态，模型是否配置不影响资料保存。作品和正文操作、资料协议及结果结构见 [架构说明](docs/architecture.md#m2-新格式持久化与启动)。

创建作品的例子；`$NOVEL_SESSION_TOKEN` 是本次启动的会话令牌：

```sh
curl http://127.0.0.1:4100/libraryAction \
  -H "Authorization: Bearer $NOVEL_SESSION_TOKEN" \
  -H 'Content-Type: application/json' \
  --data '{"data":{"apiVersion":2,"requestId":"create-first-work","expectedRevision":0,"target":{"kind":"catalog"},"operation":"createWork","payload":{"id":"first-work","title":"第一部作品"}}}'
```

资料服务支持创建／命名知识库以及追加资料版本，不调用模型。提交时使用当前 revision、明确目标、未使用的请求 ID；更新资料需匹配预期 head，并使用新版本 ID。结果未知时保留原请求，服务优先检查已提交回执。资料写入不自动采用到作品；`setKnowledgeLinks` 以作品为目标，提交完整关联库清单及各库的资料 ID → 版本 ID 映射（空映射仅关联）。版本必须存在；取消采用与关联也通过该操作提交。讨论与成果采用已开放；外部工具新增／更新资料、来源字段、冲突与原请求重试说明及可运行 JSON 示例见 [外部工具写入资料](docs/external-write.md)。外部保存后通过工作台顶部“刷新作品”查看资料与历史。

## 验证

仓库根目录：

```sh
dart run tool/version.dart --check
dart analyze
dart test agent/test packages/novel_contracts/test
```

工作台目录：

```sh
flutter test --no-pub
flutter build web --no-pub
```

Agent／契约测试覆盖格式 2、持久化、无模型 HTTP、事务去重、多作品正文隔离、记忆与版本冲突，讨论三轮与失败重试、SIGKILL 后恢复及成果采用，以及格式 1 原型回归和 Genkit DeepSeek 模拟 HTTP。外部写入验收直接提交文档 JSON 示例，覆盖工具／原始来源、鉴权、版本冲突、失败恢复与重启复用。工作台测试覆盖单作品编辑行为、多作品切换与草稿、迟到响应、知识库管理、固定版本采用、来源展示、冲突编辑和窄屏交互，以及讨论三轮交互、切换输入、成果采用、待完成回执和迟到响应；外部写入后的刷新组件测试核对原目标、来源、选择与固定采用版本。

历史固定虚构样例的三项 [真实 DeepSeek 接口烟测](docs/research/2026-10-10-deepseek-live-smoke.md) 使用格式 1 原型；M7 已完成独立虚构样例的 [格式 2 三轮真实讨论烟测](docs/research/2026-10-13-deepseek-discussion-live-smoke.md)，并核对成果保存／明确采用、完成请求去重及无模型重启回看。工程测试、演示模式与真实接口结果分别记录；中文成稿质量与实际成本仍待正式评测。0.2.0 已完成本地发布登记，未推送标签、发布分发制品或远程部署。

## 阅读入口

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
