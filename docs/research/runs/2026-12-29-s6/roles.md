# S6.1 十二个配置键的离线核对

2026-12-29 · [S6 验收条件](../../../spec/0.4.0/S6.md#验收) · 受测生产代码 `bdcb4d4`，另加同批 [S6 逐键发送测试](../../../../agent/test/s6_roles_test.dart)。Dart 3.13.7，Genkit 1.0.0。仅使用合成数据、MockClient 和临时库，真实调用 0 次。

## 逐键结果

对照 [v0.3.0 的 ferry-v1 清单](../../../../tool/model_settings/baseline/v0.3.0.json)及[固定输入](../../../../agent/test/support/model_baseline.dart)。无覆盖时沿用服务模型，本批为 `deepseek-flash`，显式关闭思考，省略采样参数。输入按 UTF-16 单元、输出按 token、单次超时按秒记录。消息摘要列为 SHA-256 前十位，测试核对含注入 schema 的完整摘要。

| 配置键 | 输入上限 | 输出上限 | 超时 | 消息摘要 | 默认请求 | 单键覆盖 | 其余请求不变 |
| --- | ---: | ---: | ---: | --- | --- | --- | ---: |
| plan | 32000 | 4096 | 90 | `49814fb68b` | 通过 | 通过 | 11/11 |
| selection | 32000 | 4096 | 20 | `49ed963213` | 通过 | 通过 | 11/11 |
| write | 32000 | 8192 | 90 | `0244227a9b` | 通过 | 通过 | 11/11 |
| edit | 32000 | 8192 | 90 | `453304fbef` | 通过 | 通过 | 11/11 |
| continuity | 32000 | 4096 | 90 | `c6d0bc7321` | 通过 | 通过 | 11/11 |
| style | 32000 | 4096 | 90 | `47f8925107` | 通过 | 通过 | 11/11 |
| memory | 24000 | 8192 | 90 | `74057d0b0d` | 通过 | 通过 | 11/11 |
| impactAdvice | 24000 | 4096 | 90 | `b28a8c019e` | 通过 | 通过 | 11/11 |
| summary | 16000 | 2048 | 90 | `d8625e7639` | 通过 | 通过 | 11/11 |
| blurb | 16000 | 2048 | 90 | `c702012916` | 通过 | 通过 | 11/11 |
| document | 16000 | 2048 | 90 | `c72001f5fd` | 通过 | 通过 | 11/11 |
| discussion | 32000 | 8192 | 90 | `f2bf8910d4` | 通过 | 通过 | 11/11 |

- [兼容测试](../../../../agent/test/model_baseline_test.dart)核对单次超时与入口总时限。write、edit、discussion 另有 90 秒操作时限。memory 按章节 JSON 计量，其他键按系统与任务提示计量。
- [配置测试](../../../../agent/test/model_settings_test.dart)有 36 组逐字段预览隔离。S6 每轮只对一个用途临时设置 Pro、high、1234 输出上限，核对预览与模拟请求体。12 次目标变更符合预期，132 次非目标请求的选项及消息摘要不变。这组值仅检验路由。
- [适配测试](../../../../agent/test/deepseek_adapter_test.dart)核对选材与写作独立生效，无效配置与越界输入零派发。[工作流测试](../../../../agent/test/workflow_test.dart)中本地 `impact` 调用数为零，[持久化测试](../../../../agent/test/model_persistence_test.dart)中显式深度建议独立绑定 `impactAdvice`，重放复用已有结果。

## 复跑

仓库根目录执行。第一条 81 项、第二条 2 项均通过，均计入 Agent 回归。

```sh
dart test agent/test/model_baseline_test.dart agent/test/model_settings_test.dart agent/test/deepseek_adapter_test.dart agent/test/s6_roles_test.dart -r expanded
dart test agent/test/workflow_test.dart agent/test/model_persistence_test.dart -n '独立审查失败，重启只重试文笔|单轮讨论、未关联资料和深度建议分别绑定' -r expanded
```
