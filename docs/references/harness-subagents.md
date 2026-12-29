# Codex 和 DeepSeek Harness 怎样组织一次委派

2026-12-29 · [调研索引](../research/README.md) · [小说工作台推演](../research/2026-12-29-novel-harness.md) · [知识库调研任务书](../research/2026-12-29-subagents-brief.md)

这是对公开实现的初步静态走读。依据为发布快照和官方文档，未运行上游测试、模型或客户端。源码能说明程序提供了哪些选择，无法证明模型在什么情况下必然选择某个工具。下文区分分支、版本与证据范围，不推断托管产品内部配置。

| 对象 | 核对范围 | 证据 |
| --- | --- | --- |
| OpenAI Codex | Rust 0.180.0，重点看原生 MultiAgentV2 入口与 V3 的回传差异 | [发布记录](https://github.com/openai/codex/releases/tag/rust-v0.180.0) · [`cc8ab2ea5654c15673ca3095fee461c88429a0c3`](https://github.com/openai/codex/commit/cc8ab2ea5654c15673ca3095fee461c88429a0c3) |
| DeepSeek Harness | dsh-v0.4.0-rc.1，重点看本地启用委派工具、会话与运行实例 | [发布候选](https://github.com/deepseek-ai/deepseek-harness/releases/tag/dsh-v0.4.0-rc.1) · [`a27af8b2726eccfcbdbffc1c79b5100248bb81bc`](https://github.com/deepseek-ai/deepseek-harness/commit/a27af8b2726eccfcbdbffc1c79b5100248bb81bc) |
| Claude Code | 同一产品内的两种上下文策略，文档对照 | [官方 Subagents 指南](https://code.claude.com/docs/en/sub-agents#how-forks-differ-from-other-subagents)，未核验源码 |

## 两条路径的相同问题

```mermaid
flowchart LR
    A["模型看到可用的委派工具"] --> B["发出具体任务和可选配置"]
    B --> C["宿主校验并创建子会话"]
    C --> D["先返回用于联系或跟踪的身份"]
    C --> E["子会话在自己的上下文中工作"]
    E --> F["消息、结果或异常"]
    F --> G["主会话据新信息决定后续"]
    D --> G
    G -->|继续调查| E
```

这是跨实现的概念图。是否公开委派工具、什么时候委派、如何构造子级、何时确认结果已交付，是四个独立问题。上游指令里出现某个名字，只能证明存在一种可表达的分工，不能据此推出必经流程。

## Codex

[本地产品文档](https://learn.chatgpt.com/docs/agent-configuration/subagents)列出用户显式委派以及项目或技能指令触发等路径。开发者可预定义角色，指定名称、用途和角色指令。父级的权限约束继续生效。具体客户端、模型、版本、配置及工具目录会影响可用行为。由此不能推断所有 Codex 模式都会主动并行。

| 追踪点 | 源码事实 | 阅读入口 |
| --- | --- | --- |
| 模型能做什么 | 工具注册按版本和配置分支。有创建、发消息、追加任务、等待、列举及中断等不同处理器。工具集合随模式变化 | [spec_plan.rs](https://github.com/openai/codex/blob/cc8ab2ea5654c15673ca3095fee461c88429a0c3/codex-rs/core/src/tools/spec_plan.rs) · [处理器索引](https://github.com/openai/codex/blob/cc8ab2ea5654c15673ca3095fee461c88429a0c3/codex-rs/core/src/tools/handlers/multi_agents_v2.rs) |
| 委派时给什么 | V2 的 `SpawnAgentArgs` 分开接收本次任务名 `task_name`、任务消息 `message`、可选角色 `agent_type`、历史选择及模型相关选项。角色可省略。工具回复和子任务交付是两个时点 | [handle_spawn_agent 与 fork_mode](https://github.com/openai/codex/blob/cc8ab2ea5654c15673ca3095fee461c88429a0c3/codex-rs/core/src/tools/handlers/multi_agents_v2/spawn.rs) |
| 谁组装子级 | `prepare` 按父路径组合任务路径，保留父线程关系，并把角色与模型选择交给配置解析。`prepare_agent_spawn_config` 处理父级运行时设置、版本、角色覆盖及限制。子级没有靠任务名去猜提示词文件的必要 | [thread_spawn.rs](https://github.com/openai/codex/blob/cc8ab2ea5654c15673ca3095fee461c88429a0c3/codex-rs/core/src/thread_spawn.rs) · [child_config.rs](https://github.com/openai/codex/blob/cc8ab2ea5654c15673ca3095fee461c88429a0c3/codex-rs/core/src/agent/child_config.rs) |
| 会不会携带历史 | 该 V2 入口的 `fork_mode` 区分 `none` 与 `all`，省略时走全历史路径。为兼容而接受的正整数也走全历史，不能当作按最近几轮安全裁剪。新线程仍可能继承运行设置 | [参数解析](https://github.com/openai/codex/blob/cc8ab2ea5654c15673ca3095fee461c88429a0c3/codex-rs/core/src/tools/handlers/multi_agents_v2/spawn.rs) · [子级启动](https://github.com/openai/codex/blob/cc8ab2ea5654c15673ca3095fee461c88429a0c3/codex-rs/core/src/agent/control/spawn.rs) |
| 何时可以跟进 | 本地执行路径预留位置，组织父子关系，创建子线程并准入初始消息。后续操作先把目标解析为线程身份，再发送带来源的消息 | [spawn_agent_internal](https://github.com/openai/codex/blob/cc8ab2ea5654c15673ca3095fee461c88429a0c3/codex-rs/core/src/agent/control/spawn.rs) · [handle_message_string_tool](https://github.com/openai/codex/blob/cc8ab2ea5654c15673ca3095fee461c88429a0c3/codex-rs/core/src/tools/handlers/multi_agents_v2/message_tool.rs) |
| 结束等于送达吗 | `notify_parent_of_terminal_turn` 分开处理完成活动和父级消息。该快照 V2 路径能转发成功结果，V3 成功分支要求工作者自己报告，不能把两者合并为一条保证。消息队列还有入队、取走和监听操作 | [completion.rs](https://github.com/openai/codex/blob/cc8ab2ea5654c15673ca3095fee461c88429a0c3/codex-rs/core/src/agent/control/completion.rs) · [mailbox.rs](https://github.com/openai/codex/blob/cc8ab2ea5654c15673ca3095fee461c88429a0c3/codex-rs/core/src/agent/control/mailbox.rs) · [版本相关工具说明](https://github.com/openai/codex/blob/cc8ab2ea5654c15673ca3095fee461c88429a0c3/codex-rs/core/src/tools/spec_plan.rs) |

**值得保留的区分**　一个角色可以开多个子线程。给同一线程追加一轮与重试上次模型调用有不同的语义。看到界面上的“已完成”并不足以保证另一端已有可采用的结果。

## DeepSeek Harness

[子代理服务说明](https://github.com/deepseek-ai/deepseek-harness/blob/a27af8b2726eccfcbdbffc1c79b5100248bb81bc/packages/subagent/subagent/README.zh.md)与[面向模型的委派工具](https://github.com/deepseek-ai/deepseek-harness/blob/a27af8b2726eccfcbdbffc1c79b5100248bb81bc/packages/subagent/tool-subagent/README.md)可以交叉阅读。DSH 将会话、一次活动执行及委派后端分开。此处的委派后端决定怎样执行子任务，与选择大模型供应商是两个维度。

```mermaid
sequenceDiagram
    participant P as 父会话
    participant T as 委派工具
    participant M as 子代理管理器
    participant C as 本地子会话
    P->>T: 任务说明、可选名称、允许范围内的预设
    T->>M: startActivation
    M->>M: 核对所有权、深度、容量、配置与历史分界
    M->>C: 创建并投递初始任务
    T-->>P: 子级名称
    opt 后续补充
        P->>M: 向既有目标发消息
        M->>C: 投递或恢复后投递
    end
    C-->>M: 结果或终止状态
    M->>M: 清理本次运行资源
    alt 父级仍可接收且要求父级投递
        M-->>P: 完成通知
    else 父级不可用
        M-->>M: 此路径不保证父级收到通知
    end
```

- **暴露工具。** [工具注册与执行](https://github.com/deepseek-ai/deepseek-harness/blob/a27af8b2726eccfcbdbffc1c79b5100248bb81bc/packages/subagent/tool-subagent/src/index.ts)按委派后端形成模型可见参数。服务、后端与工具各有职责。创建时交给后端具体提示、显示说明、可选名字和预设等。启动结果是联系子级的名称，正文成果稍后交付。
- **选择上下文。** [工具约定](https://github.com/deepseek-ai/deepseek-harness/blob/a27af8b2726eccfcbdbffc1c79b5100248bb81bc/packages/subagent/tool-subagent/README.md)和[管理器](https://github.com/deepseek-ai/deepseek-harness/blob/a27af8b2726eccfcbdbffc1c79b5100248bb81bc/packages/subagent/subagent/src/manager.ts)的 `startLocalNamed` 表明，新建会话需要足够自洽的任务说明，继承历史时有确定的分界。父级在分界之后新获得的信息应显式补充。该版本的独立预设选择限于支持它的本地 spawn，模型可选范围受配置控制。
- **控制并发。** [ActivationPool](https://github.com/deepseek-ai/deepseek-harness/blob/a27af8b2726eccfcbdbffc1c79b5100248bb81bc/packages/subagent/subagent/src/activation.ts)按树预留进程内容量。占用执行位置与累计调用花费是两回事。释放一个位置不会撤销已经发生的请求。深度上限与并发位置也相互独立。
- **联系既有子级。** [管理器](https://github.com/deepseek-ai/deepseek-harness/blob/a27af8b2726eccfcbdbffc1c79b5100248bb81bc/packages/subagent/subagent/src/manager.ts)的 `sendMessage` 检查目标及归属，支持恢复可继续的本地目标。服务文档列出的一次性外部后端不能一概视为可追加的本地线程。
- **处理结算。** 同一管理器的 `notifySettlement` 对父级存活、所属树与投递方式都有检查。父级不在线时，这条通知路径不能证明已送达。是否另有界面恢复路径要独立查证，不能由此认定数据丢失。

## Skills 与上下文对照

- [Codex Skills 指南](https://learn.chatgpt.com/docs/build-skills)区分技能目录和选中后读取的完整说明，支持显式与隐式使用。目录具体包含哪些字段受版本影响。
- [DSH 技能目录和加载工具](https://github.com/deepseek-ai/deepseek-harness/blob/a27af8b2726eccfcbdbffc1c79b5100248bb81bc/packages/skill/tool-skill/README.md)把发现与加载分开。给一个执行者技能目录与启动另一个执行者可以分别发生。
- [Claude Code 关于 fork 的对照](https://code.claude.com/docs/en/sub-agents#how-forks-differ-from-other-subagents)区分携带父会话历史的分支与从任务说明出发的独立上下文。文档提及本产品的前缀缓存复用，不能直接外推到我们的 DeepSeek 请求。

## 收到独立调研后的核验清单

供项目侧对照使用。先保留调研者的独立结论，再按同一任务对比两个实现，尤其关注与本次走读不同的发现。核对产品入口、版本、开关、源码符号和对应测试，区分已经实测的结果、静态分析和推断。

| 需要追踪的问题 | 希望看到的证据 |
| --- | --- |
| 谁决定委派 | 工具在哪个入口注册，模式或指令如何影响可见性，用户点名、项目授权和模型自主选择分别在哪一层发生 |
| 名字的作用 | 对照临时任务名、可选角色名、线程 ID、单轮 ID、重试 ID。用同一角色开两份任务时怎样寻址、避免重名和串线 |
| 如何组装 | 父级任务说明、角色指令、基础规则、模型与推理配置、工具、技能和项目约束分别从哪里来。省略角色时走什么路径，什么不能由子级覆盖 |
| 看见什么 | 新建、完整继承、裁剪材料各自是否支持，继承截止点在哪里。检查原消息之外的任务标题、摘要、共享记忆、搜索、工具输出、兄弟消息等旁路 |
| 子级如何工作 | 有无独立循环，如何选择 Skill、发现和调用 Tool、获得反馈后重新决策。区分执行单次函数和可以多轮行动的子会话 |
| 父子怎样通信 | 创建返回什么，忙时消息、空闲追问、等待与停止有何区别。区分完成活动、结果送达、父级读到、父级采用。并行工作如何汇总冲突证据 |
| 如何失败和恢复 | 追踪父级离线、子级被取消、消息迟到、同一回执重复投递、进程崩溃和冷恢复。标出哪些数据只在内存，哪些已经持久化，哪些操作可能重复扣费 |
| 资源边界 | 深度、并发、总委派数、请求、Token、时间和金额由谁限制。分开讨论结果复用、上下文共享和供应商前缀缓存，缺用量时不能当作零 |

建议独立检查上游测试、失败路径、客户端开关和证据缺口，尤其是父级离线、通知晚到、恢复后重复收件、同类子任务并发和上下文隔离。本文没有实测这些上游路径，也没有证据表明任一实现能直接保证小说防剧透、读者盲评独立性或作品版本一致性。相关迁移判断见[本项目方案](../research/2026-12-29-novel-harness.md)。
