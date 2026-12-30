"""Recompute the local H5 evidence only. No model, browser or author store."""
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
require(row["format"] == 6 and [row[k] for k in
        ["initial", "registration", "accepted", "replayed"]] == [10, 11, 12, 12], "revision")
require(len(row["drafts"]) == 2 and row["known"] == 120 * len(row["attempts"])
        and row["unknown"] == 0, "attempts")
before = row["original"].encode("utf-16-le")
fragment = row["drafts"][1]["fragment"].encode("utf-16-le")
require(before[:10] + fragment + before[28:] == row["result"].encode("utf-16-le"), "range")


def delivery(case):
    primary, trial = case["drafts"]
    report, = primary["reports"]
    require(case["format"] == 6 and case["actions"] == ["skill", "read", "spawn", "wait"], "scope")
    require(primary["sources"] == primary["cited"] and
            primary["sources"][0]["id"] == "ch-0" and not trial["sources"] and
            not trial["received"] and not trial["cited"], "independent evidence")
    require(report["use"]["run"] == report["run"] and report["use"]["adopt"] is False and
            report["use"]["reason"] and report["text"] == trial["fragment"], "report")
    attempts = {a["id"]: a for a in case["attempts"]}
    require(len(attempts) == len(case["attempts"]) == 6 and
            attempts[trial["attempt"]]["run"] == report["run"] and
            attempts[primary["attempt"]]["run"] == "start", "attribution")
    # Fresh workspaces intentionally have different draft, run and message IDs.
    return [case["result"], [d["fragment"] for d in case["drafts"]], primary["sources"],
            [a["role"] for a in case["attempts"]], case["known"], case["unknown"],
            case["initial"], case["registration"], case["accepted"], case["replayed"]]


require(delivery(row) == delivery(lines("rebuild.json")[0]), "second run")
browser = (root / "browser.txt").read_text()
for label in ["POST cancelChild 200", "已停止调查", "独立结果缺失", "POST wake 200", "已收到补充",
              "稿 B · 授权试稿", "POST register 200", "已拒绝", "POST stop 200",
              "POST correct 200", "已取消", "未保存测试"]:
    require(label in browser, label)
print("H5 evidence OK: 2700 samples, 8 history and 16 author retries, two independent runs, browser checkpoints")
