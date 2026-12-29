"""Private, human-readable report. Never interpolate free-form review text."""


def _rate(value, missing="未测"):
    return missing if value is None else f"{value:.1%}"


def _row(label, s):
    paired = f"{s['eligiblePairs']}/{s['plannedPairs']}" if "eligiblePairs" in s else "不适用"
    return (f"| {label} | {s['planned']} | {s['firstGenerated']} / {s['generated']} | "
            f"{s['lengthOk']} | {s['reviewed']} | {_rate(s['firstCompletionRate'])} / "
            f"{_rate(s['completionRate'])} | {paired} | {s['knownMicroCny']} | {s['unknownCost']} |")


def render(report, rubric):
    overall = report["overall"]
    b = report["budget"]
    lines = [
        f"# {report['run']} · 模拟评测",
        "",
        "**仅供离线验收。** 使用固定虚构稿和模拟用量，真实请求与付费均为零。"
        "无人工票时不判断文学质量，不据此推荐模型。",
        "",
        f"本轮{report['stop']}。已预留 {b['requests']} 次，其中重试 {overall['retries']} 次。"
        f"未派发 {overall['unstarted']} 题次，所有预定题次都在完成率分母内。",
        "",
        "## 任务与费用",
        "",
        "| 范围 | 题次 | 首次 / 最终生成 | 字数通过 | 已核对 | 首次 / 最终完成率 | 可配对 | 已知微元 | 未知费用次数 |",
        "| --- | ---: | ---: | ---: | ---: | --- | ---: | ---: | ---: |",
        _row("合计", overall),
    ]
    for dim, label in (("story", "故事"), ("role", "职责"), ("group", "组别")):
        for name, stats in sorted(report[dim].items()):
            lines.append(_row(f"{label} {name}", stats))
    lines += [
        "",
        f"共占用 {b['outputTokens']} 个输出 token，其中 {b['heldOutputTokens']} 个仍为预留。"
        f"按 {report['priceVersion']} 共占用 {b['microCny']} 微元，其中 {b['heldMicroCny']} 微元仍为预留。"
        "一元等于一百万微元。未知用量按上界占用预算。",
        "",
        "## 一致性",
        "",
    ]
    if overall["reviewed"]:
        density = overall["per10kHan"]
        density = "不适用" if density is None else f"{density:.2f}"
        due = _rate(overall["fulfillmentRate"], "不适用" if not overall["duePlanned"] else "未测")
        lines.append(f"复核 {overall['reviewedHan']} 个汉字，确认矛盾 {overall['contradictions']} 处，"
                     f"每万汉字 {density} 处。知情越界 {overall['knowledgeLeaks']} 处，"
                     f"{overall['pendingIssues']} 处待核对。已核对到期伏笔 {overall['due']} 条，"
                     f"计划 {overall['duePlanned']} 条，复核范围兑现率为 {due}。")
    else:
        lines.append("未测。须先核对原句、位置与可接受解释。")
    readers, editors, swaps = (report["review"][k] for k in ("readers", "editors", "swaps"))
    lines += ["", "## 匿名首轮与换位复评", ""]
    if readers["votes"]:
        lines.append(f"有效读者 {readers['validJudges']} / {readers['judges']} 人。"
                     f"左组胜 {readers['left']}、右组胜 {readers['right']}、平 {readers['tie']}、"
                     f"弃权 {readers['abstain']} 票。分歧 {readers['disputedPairs']} 题。"
                     f"换位可比 {swaps['compared']} 票，变化 {swaps['changed']} 票。")
        for side in ("left", "right"):
            replies = readers["continue"][side]
            lines.append(f"- {side} 愿意继续读 {replies['yes']}，不愿意 {replies['no']}，"
                         f"无法判断 {replies['unknown']}，明确回答中的愿读率 {_rate(replies['rate'], '不适用')}。")
    else:
        lines.append("读者偏好与继续阅读意愿未测。")
    if editors["votes"]:
        lines += ["", f"编辑 {editors['judges']} 人，首轮 {editors['votes']} 票。"
                  f"换位可比 {swaps['editorCompared']} 票，变化 {swaps['editorChanged']} 票。"]
        for side in ("left", "right"):
            stats = editors[side]
            means = "、".join(f"{rubric['dimensions'][k]['name']} {v:.2f}"
                             for k, v in stats["dimensions"].items())
            lines.append(f"- {side} 可用 {stats['usable']} 票，预计平均修改 {stats['meanMinutes']:.1f} 分钟。{means}。")
    else:
        lines += ["", "编辑可用性、修改时间与六维评分未测。"]
    lines += ["", "## 私有复算", "",
              "各题原稿引用、分故事和职责的细项及评委引文见 [report.json](report.json)。"
              "以下命令需保留本机运行目录和原代码版本。", "", "```sh",
              f"python3 -B tool/s5/evaluate.py report {report['run']} --evidence {report['evidence']}",
              "```", ""]
    return "\n".join(lines)
