# OpenAI 优先接入与双模型短题

> 后续进展见 [OpenAI L0 实测与盲评](2026-12-30-openai-l0.md)。以下保留授权前的离线检查记录。

2026-12-30 · 基线为 H6 `df27484`。作者希望先验证 OpenAI，后续结合 DeepSeek 峰谷价与同题效果选择模型。本轮仅完成 **Responses API 草稿适配、独立短题命令和离线回环检查**。两家均未获真实调用授权。未查询账户接口、创建密钥、领取额度或发起真实计数。既有服务、H5 工作台、H6 演练和作者库保持原样。

## 为什么先做同题

[GPT-6.2 Sol](https://developers.openai.com/api/docs/models/gpt-6.2-sol) 是低成本候选，[GPT-6.3 Astra](https://developers.openai.com/api/docs/models/gpt-6.3-astra) 是旗舰候选。产品定位不能替代中文写作实测。先用两者对比参数、计量、指令遵循与可见草稿，后续将 [DeepSeek L0](2026-12-30-l0-readiness.md) 的 high 档作为另一份独立样本。供应商的 high 只代表各自的推理设置，不假定推理量相同。

```mermaid
flowchart TD
    Q["S2 渡口短题，冻结 H6 题面与系统提示"] --> P["离线预览两家使用的可见材料"]
    P --> O["OpenAI 独立清单，美元核账"]
    P --> D["DeepSeek 独立清单，人民币核账，暂缓"]
    O --> G{"本批明确批准并复核费率与账户？"}
    G -->|否| S["停在离线计划"]
    G -->|是| A["Sol 计数、预留、生成与核账"]
    A -->|通过| B["Astra 计数、预留、生成与核账"]
    A & B -->|异常| H["停批，保留已知用量与未决预留"]
    B -->|通过| R["随机换位的匿名 A/B 草稿"]
    R --> I["独立读者记录事实、文风和编辑负担后解盲"]
    D -.另一批另授权.-> I
```

[OpenAI 草稿适配器](../../agent/lib/src/openai_responses.dart)统一解析标题、正文和计量。共用 [H6 短题组装](../../agent/tool/l0.dart)，从 SDK 离线生成的消息中提取相同的系统说明、前文和作者要求。把单个文本内容块转成 Responses 支持的文本，并附上[严格 JSON Schema](https://developers.openai.com/api/docs/guides/structured-outputs)。复用既有草稿契约校验非空标题与正文。此路径不向 DeepSeek 发请求。

## 范围与预算

[完整清单](runs/2026-12-30-openai-preflight/plan.json)的内容摘要为 `3dc3f53ff00884df6138efa761c330f641c535149ec4e2b10b07a04411c10069`。计算时去除 digest，递归按键排序，紧凑 JSON 编码后取 SHA-256。**本批仅提议，不代表已执行。**

| 项目 | 限制 |
| --- | --- |
| 批次 | `openai-ferry-01`。同一工作区一次认领，最晚北京时间 2027-01-06 08:00 停发 |
| 题目 | [s2-ferry-v1](../../tool/model_settings/s2-smoke.json)，约二百字。木牌验还、敲三下船舷、登船，信不拆，不透露寄信人 |
| 顺序 | 先 `gpt-6.2-sol` 后 `gpt-6.3-astra`，两者都是 high、Standard。每档 1 次输入计数、1 次生成，共最多 4 个 HTTPS POST |
| 调用边界 | 每档输入不超过 8192，输出最多 4096，含推理与不可见格式 token。计数 30 秒，生成 90 秒，整批 240 秒 |
| 数据与动作 | 仅冻结的合成文本，无工具、无采样、无历史会话，不读作品与普通服务设置。关闭截断，生成设置 `store=false`，不承诺供应商零留存 |
| 异常 | 停止整批，不跟随重定向，不自动或人工补抽，不换模型，不透支或自动改用 DeepSeek |

2026-12-30 查阅 [OpenAI 标准价目表](https://developers.openai.com/api/docs/pricing)和[缓存计费](https://developers.openai.com/api/docs/guides/prompt-caching)。下表单价为美元每百万 token，适用标准短上下文、默认 30 分钟缓存期限、无额外溢价。执行前复核账户所属组织、模型访问权限、附加费和费率。任一前提变化时停止，不沿用本清单。

| 模型 | 普通输入 | 缓存读取 | 缓存写入 | 输出 | 单次满额预留 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Sol | $2 | $0.10 | $2.50 | $10 | $0.061440 |
| Astra | $8 | $0.40 | $10 | $40 | $0.245760 |
| 合计 | | | | | **$0.307200** |

按 8192 输入全部写缓存和 4096 输出全部使用计算，逐次向上取整到微美元。输入命中、写入、普通输入分别计价，缺缓存写入数时将全部未命中量按写入价估算。推理已经包括在输出量中。**审批上限为 307200 微美元**，不抵扣赠送余额。此为按已核定条件计算的本地派发上限，实付以供应商账单为准。

[官方说明](https://help.openai.com/en/articles/4936856-understanding-and-counting-tokens)将 `POST /v1/responses/input_tokens` 列为免费。[输入计数指南](https://developers.openai.com/api/docs/guides/token-counting)明确同一模型与输入的计数覆盖格式开销。计数与生成共用输入、推理设置、结构和截断设置。只给生成增加输出上限、标准服务层、关闭结果存储三个字段。免费计数也会外发题目，必须与生成一同明确批准。超过 8192 或无法计数时禁止生成。生成回执输入量若与预数不同，保留数值证据和整笔预留，等待人工对账。

## 执行与中断

```mermaid
sequenceDiagram
    participant C as 专用命令
    participant J as OpenAI 本地账本
    participant P as OpenAI Responses
    C->>J: 独占认领，冻结清单、核价时间与盲评顺序
    Note over C,J: 认领成功后才读 Agent 环境中的 OPENAI_API_KEY
    loop Sol 通过后才继续 Astra
        C->>J: 记录一次计数尝试
        C->>P: 同模型、同输入、同结构计数
        P-->>C: 输入 token
        alt 计数有效且额度、时间足够
            C->>J: 原子发布满额预留
            C->>P: 单次非流式生成
            P-->>C: 状态、用量和结果
            C->>J: 保存允许字段与结算结果
        else 不允许派发
            C->>J: 停止整批，禁重发
        end
    end
```

1. 从仓库根运行 `dart agent/tool/openai_l0.dart plan`。默认也仅预览清单。预览包含本地工作区专属的审批标识，该标识不归档。
2. [专用入口](../../agent/tool/openai_l0.dart)的 `execute` 只供操作者收到本批单独明确授权后使用。标准输入核验本机清单标识 approve、精确额度 maxMicroUsd、十分钟内的 UTC 复核时间 checkedUtc，以及 standardRatesVerified 与 countsAndGenerations 两项确认。它只能防误操作，不能独立鉴别聊天授权人。凭证只从 Agent 环境读取，不在消息、源码或命令参数中提供。
3. 只有成功认领的进程才能生成。账本位于 `.local/openai-ferry-01.*`，假定目录与机器可信。保留锁文件与原账本，禁止删除、复制后重开或以其他批次补发。先写临时快照、刷盘、同目录原子改名，再发送。进程中断后仅允许复读。失败或未知时不自动收回预留。
4. 完成后用 `dart agent/tool/openai_l0.dart review` 只看随机换位的两稿，先记录事件顺序、保密、字数、文字自然度和修改分钟数。随后用 `dart agent/tool/openai_l0.dart inspect` 查看对应模型、尝试、耗时、token 与美元估算。保留两者相同或都不合格的可能。失败样本不参与成功盲评，也不替换。
5. 核对同一输入与获准模型、服务层、结束状态和返回结构。拒答、额外工具、重复标识、计数不符、超时、非预期档位或费用异常均停止。账本排除原始响应、请求头和推理内容。此轮不能验证长篇能力、委派策略，也不替代 0.4.0 的 DeepSeek S8.2。

## 峰谷选择与额度

按 [DeepSeek 官方价格](https://api-docs.deepseek.com/zh-cn/quick_start/pricing/)，北京时间非中国法定节假日的周一至周五 09:00–12:00、14:00–18:00 为峰段。时段检查只做提示，工作日候选峰段未核实节假日时返回 `checkHoliday`。建议峰段优先考虑仍有可用赠额的 OpenAI，空闲时段保留 DeepSeek 作为对照。币种分别核算。未验证模型效果或余额前不自动切换、定时调用或配置回退。

根据 [Pro API 额度规则](https://developers.openai.com/api/docs/guides/chatgpt-api-credits)，符合条件的订阅需激活并关联组织，首次按账期折算，到期不结转。若赠额用完而组织仍有付费余额，可能继续扣费。不能根据登录状态推断实付为零。执行前在目标组织的 [Credit grants](https://platform.openai.com/settings/organization/billing/credit-grants) 核对，不将账户信息、个人余额或组织标识写入仓库。

## 2026-12-30 离线验收

[专项测试](../../agent/test/openai/responses_test.dart) 33 项通过。两档的计数和生成请求均由本机回环服务接收并核对。计数越界时只发生一次模拟计数。并发争用只能生成一组结果。首笔生成发出后强杀，复读保留 61,440 微美元，不补发。模拟的错模型、费率层不符、重复响应、拒答、额外工具、纯推理却有正文、缓存溢出、计数差异及迟到回包均停批。复审后增补了异常计量数值留证，并将授权上限和两笔最大预留统一为 307,200 微美元。

| 命令 | 结果 |
| --- | --- |
| `dart analyze` 和本批 Dart 文件格式检查 | 通过 |
| `dart test agent/test packages/novel_contracts/test -j 2 -r expanded` | 716 项通过，包含 OpenAI 33 项和 DeepSeek L0 41 项 |
| `python3 -B -m unittest discover -s tool/s5` | 43 项通过 |
| `dart run tool/version.dart --check` | 0.3.0 保持不变 |
| 无参和 plan 各生成一次 | 输出逐字节一致，独立复算金额与内容摘要相符 |

[检查摘录](runs/2026-12-30-openai-preflight/checks.txt) · [文件指纹](runs/2026-12-30-openai-preflight/SHA256SUMS)。未改动工作台，本批未重跑浏览器界面验收或 Flutter 测试。未验证远端 TLS、账户权限、余额、返回模型标识和真实生成效果。回环响应仅供工程检查，不能用于文笔排名。
