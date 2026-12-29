"""Recompute the local H4 evidence only. No model, browser or author store."""
import json
import re
from pathlib import Path

root = Path(__file__).resolve().parent

def lines(name):
    return [json.loads(s) for s in (root / name).read_text().splitlines()]

def require(condition, label):
    if not condition:
        raise ValueError(label)

trials = lines("perf.jsonl")
require(len(trials) == 9 and {(j["n"], j["round"]) for j in trials} ==
        {(n, i) for n in [100, 500, 1000] for i in [1, 2, 3]}, "trials")
for trial in trials:
    for key, cap in [("save", 300), ("read", 200), ("diff", 300)]:
        sample = sorted(trial["samples"][key])
        require(len(sample) == 100 and sample[0] >= 0 and
                sample[94] == trial[key][1], key)
        if trial["n"] == 1000:
            require(sample[94] <= cap, "p95")
crash = lines("crash.jsonl")
require(len(crash) == 4 and {r["stage"] for r in crash} ==
        {"before", "during", "committed", "received"}, "crash")
for r in crash:
    require(r["n"] == 1000 and len(r["restartAndRetryMs"]) == 2 and
            all(0 < ms <= 5000 for ms in r["restartAndRetryMs"]), "retry")
times = re.findall(r"^(?:accept|register) (?:before|during|committed|received) retry [01] = (\d+) ms$", (root / "checks.txt").read_text(), re.M)
require(len(times) == 16 and all(0 < int(ms) <= 5000 for ms in times), "author recovery")
baseline, = [j for j in lines("baseline.jsonl") if j["chapters"] == 100]
require(baseline["snapshotBytes"] == 33326810, "baseline")
runs = lines("hundred.jsonl")
hundred, = [j for j in runs if j.get("chapters") == 100]
require(hundred["fullCopies"] == 0 and hundred["logicalBytes"] < 33326810 and
        runs[-1]["local"]["reextracted"] == [2], "history")
row = lines("replay.json")[0]
require(row["format"] == 5 and [row[k] for k in
        ["initial", "registration", "accepted", "replayed"]] == [10, 11, 12, 12], "revision")
require(len(row["drafts"]) == 2 and row["known"] == 120 * len(row["attempts"])
        and row["unknown"] == 0, "attempts")
before = row["original"].encode("utf-16-le")
fragment = row["drafts"][1]["fragment"].encode("utf-16-le")
require(before[:10] + fragment + before[28:] == row["result"].encode("utf-16-le"), "range")
def delivery(case):
    attempts = case["attempts"]
    require(len({a["id"] for a in attempts}) == len(attempts), "attempt identity")
    drafts = []
    for draft in case["drafts"]:
        require(any(a["id"] == draft["attempt"] for a in attempts), "draft attempt")
        drafts.append({k: v for k, v in draft.items() if k not in ["id", "attempt"]})
    return [case["result"], drafts, case["actions"], [a["role"] for a in attempts],
            case["known"], case["unknown"], case["accepted"], case["replayed"]]

second = lines("rebuild.json")[0]
require(delivery(row) == delivery(second), "fresh reconstruction")
browser = (root / "browser.txt").read_text()
for label in ["原号重试", "已接受", "已保存 · 第 2 版", "未保存测试", "POST acceptProposal 409",
              "已拒绝", "已停止新任务与登记", "未配置模型"]:
    require(label in browser, label)
print("H4 evidence OK: 2700 samples, 8 history retries, 2 drafts, browser checkpoints")
