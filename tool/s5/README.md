# S5 中文小说离线评测

[阶段验收](../../docs/spec/0.4.0/S5.md#验收记录) · [隔离与恢复架构](../../docs/architecture/evaluation.md) · [三批演练记录](../../docs/research/2026-12-29-s5-evaluation.md)

从仓库根目录执行。使用 macOS 或 Linux、Python 3.11 以上标准库和项目已有的 Dart 依赖。首次准备开发环境见[本地运行](../../README.md#本地运行)。无需启动工作台、服务、加载 .env 或提供密钥。只有列计划、生成模拟稿和续跑需要本地 Dart。复算不启动 Dart，不访问网络。

## 跑第一批

```sh
python3 -B tool/s5/evaluate.py
python3 -B tool/s5/evaluate.py run practice
python3 -B tool/s5/evaluate.py report practice
```

无参数等同于 `plan`，只打印拟定清单。每个 `run` 必须用新编号，目录固定为 `.local/evaluations/<编号>/`。优先阅读该目录的 `report.md`，再用 `report.json` 核对细项。历史汇总要求归档时的源码指纹。H1 加入 Agent 源码后，请按[冻结副本复跑步骤](../../docs/research/2026-12-29-h1-acceptance.md#复跑)从本地 `81a28af` 导出合成资料并复算，保留当前工作区和历史归档。

[题库](corpus.json)中每题有生成题面 prompt、复核答案 answer 和盲评问题 review。题目与[样稿](drafts.json)由本项目编写，渡口题沿用[公开回归设定](../s8/case.json)。每题有两篇不同的模拟答稿。两组沿用相同的写作或改稿角色参数，仅用于检验流程。新实验采用[六维中文量表](rubric.json)前仍需校准评委。

| 用途 | 故事 | 题目 | 演练内容 |
| --- | --- | --- | --- |
| public | 渡口来信 | 4 篇续写 | 密封信与敲船规矩、证词早到与迟到、归还借牌 |
| dev | 潮声铺 | 续写、改稿各 1 | 交换规则、兑现引航承诺与记忆错误 |
| calibration | 两张收据 | 续写、改稿各 1 | 母女同名、不同收据与代签边界 |
| holdout | 站钟慢七分 | 续写、改稿各 1 | 慢七分的钟、缺少记录和局部否定 |

默认选前三组。重复传 `--split` 可指定本轮范围，所有故事只归一个用途。仓库内 holdout 已公开，只用于演练。实际留出验证需另行封存获准的未见故事。真实评测、人评规模和预算须提前确认，工具无在线入口。

## 控制预算与中断

```sh
python3 -B tool/s5/evaluate.py plan --split dev --seed 27 --max-retries 1
python3 -B tool/s5/evaluate.py run cap --max-requests 1 --max-output-tokens 8192 --max-micro-cny 67536 --seconds 600
python3 -B tool/s5/evaluate.py run interrupted --faults --pause-after 3
python3 -B tool/s5/evaluate.py resume interrupted
```

- 默认顺序种子 20261229，时限 3600 秒，最多重试 1 次，可设 0–5 次。默认额度按每题次所有尝试上界求和。金额单位为微元，一元等于一百万微元。时限包含暂停时间。
- `--faults` 让前六个题次依次经历首次截断后成功、持续 HTTP 429、被拦截、持续超时、成功缺用量、持续截断。其余正常。模拟用量固定，允许缺失，不能用来估算真实模型花费。
- `--pause-after N` 在本进程派发 N 次后、下次派发前暂停。进程异常退出后也用 `resume`，先校验原清单和账本。已成功、已拦截、已耗尽重试的题次不会重发。未知尝试继续占用额度。到达限额、截止时间或任务耗尽时封存本轮。封存后只能复算，不追加派发、不放宽预算。
- 代码、依赖锁、样本或规则变化会阻止混版复算。保留原代码版本与完整私有目录。不要删除账本、手改清单、覆盖运行标记或把目录链接到作者数据。

## 发卷和收卷

1. 负责人先确认模拟稿没有暗示身份的内容。只交付 `blind/round1.json`。该文件含背景、问题、A/B 原稿、评分锚点和空票。收齐第一轮且评委无法查阅旧答卷后，再交付 `blind/round2.json`。不得发出目录、清单、复核表、私有映射或报告。
2. 给每名评委分配稳定匿名代号，使用字母、数字、下划线和短横线，最长 48 个字符。每人只承担一种身份。把已填的 templates 对象合成运行根目录下的 `ballots.json` 数组，删除未填票。保留 pack 和 item。对照稿随第二轮换位，换位结果不增加正式票数。
3. 读者填写 choice、两侧 continue 和理由。choice 可取 A、B、tie、abstain。继续阅读可填 true、false、null。编辑填写两稿的可用性、修改分钟数和每维整数分、逐字引句与理由。参考[量表](rubric.json)，2 和 4 分取相邻锚点之间。相同句子默认定位第一次出现，可引用更多上下文。
4. 锁定原始答卷再由负责人复算。第二轮要求同一匿名代号已提交对应首轮票。完全重复的记录只计一次，意见冲突或混入另一批的票会中止复算。导入时提交本版全部已收票据，保留此前原票。

## 核对任务与一致性

由持有答案的复核者单独操作。将 `checks-template.json` 中已核完的条目组成 `checks.json` 数组。保留 manifest、task 和 output。task 首段为题号，用它查题库。output 指向 `objects/<output>.json` 中的正文或替换片段。改稿在原文 Unicode 码点区间 `[start, end)` 内替换，检查重建全文，区间外逐字保留。

- prose、viewpoint、intent 分别表示是否为小说正文、视角正确、写作或改稿意图达成。must、forbid、due 依答案清单原顺序填写布尔值。true 分别表示必做发生、**禁做发生**、到期兑现。未到期线索不填入 due。reason 说明判断依据。
- issues 逐条列出疑点，无疑点填空数组。prior 在题面 context 全文中定位，current 在重建后的当章正文定位，均从 0 按 Unicode 码点计数，包括章号、标点和换行。允许的 kind 为 knowledge、other，decision 为 confirmed、cleared、pending。证据缺失的一侧填 null，只能标为 pending。先检查梦境、猜测、谎言和延迟揭示等可能解释。
- 下例为给渡口题人为植入越界句的独立反例，假定该句从当章第 0 位开始。必须用实际稿件中的原句和位置提交。

```json
{
  "kind": "knowledge",
  "decision": "confirmed",
  "prior": {"chapter": 2, "start": 31, "quote": "林舟决定明日再拆信。"},
  "current": {"chapter": 3, "start": 0, "quote": "他早已读完信中署名。"},
  "reason": "信仍密封，前文没有获取署名的途径。"
}
```

## 复算与解释

```sh
python3 -B tool/s5/evaluate.py report practice
python3 -B -m unittest discover -s tool/s5 -v
```

`report` 读取当前全部票与复核表，规范化后在 objects 保存证据快照。用报告末尾的 `report <编号> --evidence <摘要>` 重放指定快照。该命令会刷新本轮的报告视图，原账本、票据快照与盲评包保持不变。

- 生成成功、长度合格、人工确认任务完成分开报告。完成率以清单全部题次为分母，失败、拦截或未派发均未完成。若尚有可能达标的稿件缺复核，对应完成率为未测。统计原稿的 Han 字数与非空白码点数，绝不裁尾凑字数。
- 可配对率按两侧都成功的题对计算。矛盾密度只使用已复核正文的汉字，伏笔只计已复核的到期项，另列计划分母。未测和不适用在 JSON 比率中均为 null，结合覆盖量区分。
- 按故事、职责分别报告质量、偏好和代价。读者有效人数去除只投弃权者。继续读的分母为明确回答，包括选择弃权但明确回答继续读的票。无票不打分，无加权总排名。耗时为本机模拟链路时间。
