"""Recompute the three public, synthetic S5 aggregates from archived events.

This intentionally does not regenerate the reviewers' private assignment.
Use the original project revision, with Python 3.11+ and no Dart process.
"""
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[3] / "tool/s5"))

import runner
import scoring


def require(condition, message):
    if not condition:
        raise ValueError(message)


def replay(run, config, cases, drafts):
    tasks = runner.schedule(cases, run["splits"], run["seed"], run["faults"])
    require([t["id"] for t in tasks] == run["schedule"], "任务顺序已变")
    indexed = {t["id"]: t for t in tasks}
    objects, messages, rows = {}, {}, []
    tokens = amount = held_tokens = held_amount = 0
    for a in run["attempts"]:
        task = indexed[a["task"]]
        _, ceiling, quote = runner.allocation(config, task["role"])
        require((ceiling, quote) == (a["reservedOutput"], a["reservedMicroCny"]), "预留不符")
        tokens += ceiling if a["output"] is None else a["output"]
        amount += quote if a["cost"] is None else a["cost"]
        held_tokens += ceiling if a["output"] is None else 0
        held_amount += quote if a["cost"] is None else 0
        require(messages.setdefault(task["pair"], a["messagesRef"]) == a["messagesRef"], "同题输入不同")
        usage = {"attempt": {"elapsedMs": a["elapsedMs"]}}
        if a["input"] is not None:
            usage["inputTokens"] = a["input"]
        result = {"usage": usage}
        if a["status"] in {"success", "truncated"}:
            text = drafts[task["case"]][runner.SIDES.index(task["group"])]
            if a["status"] == "truncated":
                text = text[:30]
            require(runner.digest(text) == a["outputRef"], "输出与样稿不符")
            objects[a["outputRef"]] = text
            result["outputRef"] = a["outputRef"]
        rows.append({**a, "result": result})
    summary, _, _ = scoring.evaluate(tasks, rows, cases, objects.__getitem__, [])
    require(summary["overall"] == run["overall"], "统计结果不符")
    require(run["budget"] == {"requests": len(rows), "inFlight": 0, "unpriced": 0, "overruns": 0,
                              "outputTokens": tokens, "microCny": amount,
                              "heldOutputTokens": held_tokens, "heldMicroCny": held_amount}, "费用或用量不符")
    print(run["run"], "通过", len(rows), "次尝试", summary["overall"]["eligiblePairs"], "对可盲评")


if __name__ == "__main__":
    data = runner.read(HERE / "offline.json")
    cases, _, drafts, versions = runner.load()
    require(data["versions"] == versions, "请使用归档时的代码、样本、量表和依赖锁")
    for run in data["runs"]:
        replay(run, data["config"], cases, drafts)
