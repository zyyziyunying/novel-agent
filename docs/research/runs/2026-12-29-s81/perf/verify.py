"""Recompute S8.1 performance gates using synthetic JSONL only."""

import json
import math
from pathlib import Path
import re
import statistics
import sys


HERE = Path(__file__).resolve().parent
DATA = Path(sys.argv[1]) if len(sys.argv) > 1 else HERE
POLICY = json.loads((HERE.parents[4] / "tool/s1/protocol.json").read_text())
OPS = ("save", "read", "diff")


def check(ok, item):
    if not ok:
        raise ValueError(item)


def records(name):
    raw = (DATA / f"{name}.jsonl").read_text()
    check(not re.search(r"authorization|bearer |sk-[a-z0-9]{16,}|api_key|/Users/|reasoning_content",
                        raw, re.I), f"{name}: unexpected private field")
    return [json.loads(line) for line in raw.splitlines()]


def positive(value):
    return type(value) in (float, int) and math.isfinite(value) and value > 0


trials = records("trials")
check([(r["n"], r["round"]) for r in trials] ==
      [(n, i + 1) for n in POLICY["sizes"] for i in range(POLICY["rounds"])],
      "incomplete or duplicated trials")
for row in trials:
    for op in OPS:
        values = row["samples"][op]
        check(len(values) == POLICY["samples"] and all(map(positive, values)), op)
        p95 = sorted(values)[math.ceil(len(values) * .95) - 1]
        check(row[op] == [statistics.median(values), p95], f"{op}: inconsistent statistics")
        if row["n"] == 1000:
            check(p95 <= POLICY["max_ms"][op], f"{op}: over limit")
    print(row["n"], row["round"], "save/read/diff P95 ms", *(row[k][1] for k in OPS))

crashes = records("crash")
check([c["stage"] for c in crashes] == ["before", "during", "committed", "received"], "stages")
for c in crashes:
    times = c["restartAndRetryMs"]
    check(c["n"] == 1000 and len(times) == 2 and
          all(positive(ms) and ms <= POLICY["max_ms"]["recovery"] for ms in times), c["stage"])
print("max recovery ms", max(max(c["restartAndRetryMs"]) for c in crashes))

old, current = records("v020"), records("current")
sizes = [10, 25, 50, 75, 100]
check([r["chapters"] for r in old] == sizes, "v0.2.0 sample")
check([r["chapters"] for r in current[:-1]] == sizes + [101], "current sample")
for r in old:
    n = r["chapters"]
    check(r["textBytes"] == n * 6000 and r["copiedChars"] == 1000 * n * (n - 1), "old text")
for r in current[:-1]:
    n = r["chapters"]
    check(r["textBytes"] == n * 6000 and r["extractions"] == n, "incremental extraction")
    check(r["fullCopies"] == 0 and r["fragmentChars"] == 800 * (n - 1), "projection")
before = old[-1]["snapshotBytes"]
for key in ("compatibilityBytes", "logicalBytes"):
    size = current[-3][key]
    check(0 < size < before, key)
    print(key, size, f"vs {before} ({1 - size / before:.2%} smaller)")
local = current[-1]["local"]
check(local["editFragment"] == 402 and local["blurbCalls"] == ["blurb"], "local input")
check(local["summaryBuildCalls"] == 115 and positive(local["reopenMs"]), "summary and reopen")
check(local["reextracted"] == [2] and local["reviews"] == 0, "local edit and replay")
for op in ("chapterGet", "proposalGet", "query", "descriptionPost", "wordPost", "replayPost"):
    check(positive(local[op]["bytes"]) and positive(local[op]["ms"]), op)

if DATA == HERE or (DATA / "delta.json").is_file():
    delta = json.loads((DATA / "delta.json").read_text())
    lines = (HERE.parents[1] / "2026-12-28-s8/v030.jsonl").read_text().splitlines()
    baseline = next(r for r in map(json.loads, lines) if r.get("chapters") == 100)
    check(delta["chapters"] == 100, "delta sample")
    common = 1 + sum(v[1] for v in delta["unchangedTables"].values())
    tables = delta["newTables"]
    extra = sum(v[1] for v in tables.values())
    prior, latest = delta["before"], delta["after"]
    check(prior["logicalBytes"] == baseline["logicalBytes"] == common + prior["objects"][1],
          "v0.3.0 accounting")
    check(latest["logicalBytes"] == current[-3]["logicalBytes"] ==
          common + extra + latest["objects"][1], "current accounting")
    objects = delta["newObjectsByReference"].values()
    for i in range(2):
        check(sum(v[i + 1] for v in objects) == latest["objects"][i] - prior["objects"][i],
              "new object accounting")
    for kind in ("attempts", "bindings", "products"):
        key = kind + ("ByRole" if kind == "attempts" else "ByKind")
        check(sum(delta[key].values()) == tables["model_" + kind][0], key)
    print("logical growth bytes", extra + sum(v[2] for v in objects))
print("S8.1 synthetic performance gates passed")
