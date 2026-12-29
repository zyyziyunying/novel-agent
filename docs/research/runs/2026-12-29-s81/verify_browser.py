"""Check the captured synthetic browser run. No server, browser, or model needed."""

from collections import Counter
from hashlib import sha256
import json
import math
from pathlib import Path

events = [json.loads(s) for s in Path(__file__).with_name("browser.jsonl").read_text().splitlines()]


def check(ok, label):
    if not ok:
        raise ValueError(label)


def digest(text):
    return sha256(text.encode("utf-8")).hexdigest()


first, second = "external-example-work", "ferry"
initial = "林舟走上渡口。\n他读到了陈默的名字。\n远处传来一声汽笛。"
replacement = "信纸被雨水洇开，署名处只剩一团墨迹。林舟还不知道凶手是谁。"
bodies = ["", "山城入夜了。\n守门人把灯挂回了檐下。", "", initial,
          initial.replace("陈默的名字", replacement), initial + "林舟收好信。"]
parents = [[first, 1, None], [first, 2, 1], [second, 1, None], [second, 2, 1],
           [second, 3, 2], [second, 4, 2]]
versions = [[w, n, digest(b)] for (w, n, _), b in zip(parents, bodies, strict=True)]
attempts = [[first, "memory", "completed", 1, "off"], [second, "memory", "completed", 1, "off"],
            [second, "edit", "completed", 1, "high"], [second, "edit", "completed", 1, "off"]]

requests = [r for r in events if "method" in r]
check(len(requests) == 47, "request count")
counts = Counter()
calls = 2
for r in requests:
    check(r["status"] == 200 and math.isfinite(r["upstreamMs"]) and r["upstreamMs"] > 0, "HTTP")
    counts[r["path"]] += 1
    if r.get("op") == "proposeEdit":
        calls += 1
    if not r.get("drop"):
        check(r["attempts"] == calls, "unexpected model activity")
check([counts["/v3/" + p] for p in ("model-settings", "model-settings/preview",
                                   "model-history", "model-binding")] == [5, 8, 2, 3], "reads")
actions = [r for r in requests if r["path"] == "/v3/action"]
check([(r["op"], r["revision"], r["reused"]) for r in actions] == [
    ("proposeEdit", 12, False), ("rejectProposal", 13, False),
    ("proposeEdit", 14, False), ("acceptProposal", 15, False),
    ("restoreVersion", 16, False), ("saveChapter", 17, False),
    ("saveChapter", 17, True), ("restoreVersion", 18, False)], "action receipts")
check([r for r in events if "mode" in r] == [{"mode": "fixture"}, {"mode": "offline"}], "mode")
check(actions[5]["drop"] and actions[6]["identical"] and
      events.index(actions[5]) < events.index({"mode": "offline"}) < events.index(actions[6]),
      "restart between lost response and identical retry")

states = [r["state"] for r in events if "state" in r]
check(states[2] == states[3], "restart changed persisted state")
expected = [(11, 2, 2), (15, 3, 3), (17, 4, 4), (17, 4, 4), (18, 2, 4)]
for s, (revision, head, total) in zip(states, expected, strict=True):
    check(s["revision"] == [[revision]] and s["integrity"] == [["ok"]] and not s["fk"], "database")
    check(s["heads"] == [[first, 1, 2, 0], [second, 1, head, 0]], "current version")
    check(s["versions"] == [[first, "ch", 2], [second, "ch", total]] and
          s["hashes"] == versions[:2 + total], "history or text outside selection")
    check(s["memory"] == [[first, 1]] + ([[second, 1]] if head == 2 else []), "memory validity")
    decisions = [] if revision == 11 else [[second, "accepted", 1], [second, "rejected", 1]]
    check(s["proposals"] == decisions, "author decisions")
    n = 2 if revision == 11 else 4
    check(s["calls"] == attempts[:n] and s["count"] == [[n]], "one-off model settings")

post = events[-1]["post"]
check(post["lineage"] == parents and post["active"] == [[first, 1, 2], [second, 1, 2]], "restoration")
check(post["receiptRevisions"] == list(range(1, 19)), "duplicated or missing receipt")
check(post["config"] == [[0, "builtin-v0.3.0", 0, 0, 0]], "saved configuration changed")
print("S8.1 browser evidence OK: 47 HTTP requests, 4 local attempts, 18 revisions, 1 save replay")

# The independent resize regression saves the manual edit before the proposal.
fixed = json.loads(Path(__file__).with_name("browser-resize.json").read_text())
before, after = fixed["before"], fixed["after"]
check(before == states[0], "resize fixture differs")
check([r.get("mode", r.get("op")) for r in fixed["events"]] == [
    "fixture", "saveChapter", "offline", "saveChapter", "restoreVersion",
    "fixture", "proposeEdit", "acceptProposal", "restoreVersion"], "resize sequence")
writes = [r for r in fixed["events"] if "op" in r]
check(all(r["status"] == 200 for r in writes) and
      [r["revision"] for r in writes] == [12, 12, 13, 14, 15, 16] and
      [r["reused"] for r in writes] == [False, True, False, False, False, False] and
      writes[0]["drop"] and writes[1]["identical"], "resize retry")
check(fixed["lineage"] == parents and fixed["active"] == post["active"] and
      fixed["receiptRevisions"] == list(range(1, 17)), "resize lineage")
expected_hashes = versions[:4] + [[second, 3, digest(bodies[5])], [second, 4, digest(bodies[4])]]
check(after["hashes"] == expected_hashes and after["proposals"] == [[second, "accepted", 1]]
      and after["revision"] == [[16]] and after["calls"] == attempts[:2] + attempts[3:]
      and after["count"] == [[3]], "resize edits")
for key in ("versions", "heads", "memory", "integrity", "fk"):
    check(after[key] == states[-1][key], f"resize: {key}")
print("S8.1 resize retest OK: 16 revisions, replay, manual save, selection edit and restoration")
