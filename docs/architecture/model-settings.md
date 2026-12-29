# 0.4.0 S1 角色配置与预览

[需求、角色表和验收](../spec/0.4.0/S1.md) · [原有工作流](s7.md) · [上下文读取范围](s5.md) · [后续模型适配](../spec/0.4.0/S2.md)

2026-12-28。S1 交付纯 Dart 契约和可离线运行的 Agent 内存实现。图中虚线表示 S1 之后的接入点。[S2 适配器](deepseek-adapter.md)已接入生成路径，[S3 持久化与迁移](model-bindings.md)已实现设置接口和调用记录。

## 整体边界

```mermaid
flowchart TB
    subgraph Shared["novel_contracts · 严格 JSON"]
        R["ModelRole、ModelOverrides、ProfileVersion"]
        C["ModelCapability · 每种模型和档位的能力"]
        S["SettingsPreview、RoleSnapshot、SettingsConflict"]
        H["GenerationSettings、ModelCallRecord、ModelUsage"]
    end
    subgraph Agent["Agent · 内存配置"]
        E["服务模型别名和运行模式"] --> B["0.3.0 兼容基线"]
        A["方案版本和启用指针"] --> L["逐角色逐字段合并"]
        W["作品覆盖和本次设置"] --> L
        B --> L --> V{"能力与预算校验"}
    end
    R --> A & W
    C --> V
    V -->|有效值或冲突| S
    S -->|有效任务可绑定| H
    S -.-> U["S4 工作台"]
    H -.-> M["S2 模型适配"]
    H -.-> D["S3 任务与 SQLite"]
    H -.-> T["S5 隔离评测"]
```

- [共享入口](../../packages/novel_contracts/lib/src/model_settings.dart)仅依赖纯 Dart 和已有的 crypto。复用严格字段校验及递归只读 JSON。字段白名单排除密钥、请求头、请求地址、原始推理、提示词和输出格式覆盖。
- [Agent 配置](../../agent/lib/src/model_settings.dart)的 `fromEnvironment` 沿用服务模型别名和演示模式优先级，未指定模型时用 `deepseek-flash`。配置只保留别名和运行模式。无密钥可读写配置，预览没有网络、模型、正文仓库或写锁依赖。
- [解析器](../../agent/lib/src/model_settings_resolver.dart)默认只认识服务别名的兼容请求形状，显式关闭思考，省略两个采样字段。测试注入的能力表和第二模型不随产品启用。能力键为供应商、模型和档位的组合，条目带接口、适配器、版本和证据。仅有文档或 SDK 证据的组合不能通过预览。S2 的 deepSeekSettings 提供[通过模拟验证的能力表](../research/2026-12-28-s2-deepseek.md)。
- 角色预算见[兼容基线](../../tool/model_settings/baseline/v0.3.0.json)。输入上限只能收紧。记忆以章输入 JSON 的 UTF-16 长度计，其他按原系统提示加应用输入计，均不含 SDK 额外封装。输出和超时取服务、能力两项上限中较小者作为校验门槛，超限报错。S1 默认服务上限取原有最大值 8,192 token 和 90,000 ms。选材单次 20 秒，写作、改稿、讨论另保留含选材的整体 90 秒，工作台 HTTP 的 110 秒独立。

## 工作流与调用职责

```mermaid
flowchart LR
    A["起草或选段改稿"] --> B["可选 selection"] --> C["write 或 edit"]
    C --> D["可选 continuity"]
    C --> E["可选 style"]
    F["单轮讨论"] --> G["可选 selection"] --> I["discussion"]
    J["补建"] --> K{"可复用？"}
    K -->|是| L["本地回放"]
    K -->|否| M["memory"]
    L & M --> N["本地 impact · 零调用"]
    O["作者发起深度建议"] --> P["impactAdvice"]
    Q["章、区间、卷、全书"] --> R["summary"]
    T["作品简介"] --> U["blurb"]
    V["资料简介"] --> W["document"]
    X["规划"] --> Y["plan"]
```

预览列出可能用到的角色。是否真的选材、提取、命中旧摘要由后续运行路径确定。单独审查只列所选审查项。接受提案后补建单独解析。临时设置由调用者随请求传入，不能写入方案或带到下一轮。未关联作品的资料简介没有作品覆盖。S3 由宿主按资料版本核对作品关联。

## 保存与解析

```mermaid
flowchart TD
    A["编辑草稿"] --> B{"期望配置修订匹配？"}
    B -->|否| X["返回当前修订和启用版本"]
    B -->|是| C["按动作构造候选状态"]
    C --> S["保存新方案版本，启用指针不变"]
    C --> T["启用或恢复，校验工作区与已有作品覆盖"]
    C --> W["替换或清空单个作品覆盖"]
    S & T & W --> R["基线 → 工作区 → 作品 → 本次"]
    P["纯预览"] --> R
    R --> D{"逐字段检查"}
    D -->|上层改变模式使继承采样不兼容| H["保留原值，标注停用和原因"]
    D -->|直接矛盾或超限| F["定位角色、层、字段，拒绝变更"]
    H --> V["生效参数与字段来源"]
    D -->|有效| V
    V --> J{"操作类型"}
    J -->|预览| K["只读结果"]
    J -->|写操作全部通过| L["返回新配置，配置修订加一"]
```

方案版本保存完整的稀疏覆盖。复制时使用新方案 ID 并指定父版本，父版本仅表示来源。工作区内置版本 `builtin-v0.3.0` 只读。修改产生新版本，恢复只移动指针。作品按 ID 保存覆盖，与当前启用版本动态合并。更新时替换整份作品覆盖，删除某字段恢复继承。失败保留旧状态。S1 的期望修订校验针对传入的当前状态，持久化并发控制、写入去重与跨进程恢复属于 S3。

### 渡口来信推演

工作区给 `write` 设置温度 1.1，甲作品覆盖为 0.8，乙作品显式清空。甲作品仅本次提交 `{"roles":{"write":{"thinking":"high"}}}`。使用测试能力表可得到以下结果。

| 范围 | 思考 | 温度发送策略 | 温度来源 |
| --- | --- | --- | --- |
| 工作区 | off | 发送 1.1 | workspace |
| 甲作品 | off | 发送 0.8 | work |
| 甲作品本次 | high | 省略，停用项记录 0.8 和原因 | work |
| 乙作品 | off | 省略，显式清空 | work |
| 甲作品下一次 | off | 发送 0.8 | work |

同层同时指定 high 和非空温度会产生冲突。候选值只用于试验。参数摘要对排序后的有效字段 JSON 取 UTF-8 SHA-256，整数采样值统一表示，省略未发送字段。来源、停用值、角色和版本另存。预览摘要覆盖整个预览，含原请求摘要、作品、配置修订、版本及角色结果。只能将无冲突、无未保存草稿且匹配原请求的任务预览绑定到新请求。旧回执仍按原命令指纹核对。

## v3 契约

下表冻结 [请求](../../packages/novel_contracts/lib/src/model_settings/requests.dart) 和 [结果](../../packages/novel_contracts/lib/src/model_settings/snapshots.dart) 的应用层字段。现有 v3 外层的 `apiVersion` 和业务 `revision` 独立保留。S1 未注册 HTTP 路由。

| 路径或位置 | 输入 | 返回 |
| --- | --- | --- |
| GET `/v3/model-settings` | 可选 `work`、`version`，缺省选启用版本 | `SettingsCatalog` 包含 configRevision、activeVersion、versions 目录、selected 详情、work、workOverrides、capabilities、mode |
| POST `/v3/model-settings/preview` | `kind`，可选 work、reviews、workspaceDraft、workDraft、temporary。settings 查全表，具体任务按种类和审查清单决定角色 | `SettingsPreview` 包含 configRevision、version、work、kind、requestDigest、roles、conflicts。角色快照有 parameters、parameterDigest、sources、disabled、samplingPolicy、capabilityVersion、meter、operationTimeoutMs |
| POST `/v3/model-settings` | `requestId`、`expectedConfigRevision`、`action` 及下表对应参数 | 成功读取新状态的 SettingsCatalog。修订冲突为 code=config_revision_conflict、configRevision、activeVersion。组合冲突由预览返回 role、layer、field、code、message |
| 新建生成请求的可选 `modelSettings` | `GenerationSettings` 包含 configRevision、version、previewDigest、可选 temporary，请求身份沿用外层 | 结果可选 `modelCall`，含 bindingId、snapshot、usage、responseModel、elapsedMs、finishReason。历史缺项保留未知 |

| action | 参数 |
| --- | --- |
| save | profile、name、parent（首次可为 null）、overrides。宿主另分配版本 ID 和 UTC 毫秒时间 |
| activate / restore | version |
| setWork | work、overrides |
| clearWork | work |

各层覆盖统一为 `{"roles":{"角色键":{"字段":值}}}`。模型与供应商成对选择。缺字段继承，只有 temperature 和 topP 可设 null。用量只允许输入、输出、思考、缓存计数与金额、币种、价格版本，缺测不补零，估算与实付分开。原始推理内容不属于任何配置或用量字段。
