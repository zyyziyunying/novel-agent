"""Offline scoring. Machine checks, evidence adjudication and votes stay separate."""
from __future__ import annotations

from collections import Counter
import json
import re

import blind

# Script=Han, enumerated with Dart 3.13.7 RegExp(unicode: true). Count code
# points, not UTF-16 units, graphemes, CJK punctuation or all East Asian text.
_HAN = re.compile("[" + "".join(chr(a) + "-" + chr(b) for a, b in (
    (0x2e80, 0x2e99), (0x2e9b, 0x2ef3), (0x2f00, 0x2fd5), (0x3005, 0x3005),
    (0x3007, 0x3007), (0x3021, 0x3029), (0x3038, 0x303b), (0x3400, 0x4dbf),
    (0x4e00, 0x9fff), (0xf900, 0xfa6d), (0xfa70, 0xfad9), (0x16fe2, 0x16fe3),
    (0x16ff0, 0x16ff1), (0x20000, 0x2a6df), (0x2a700, 0x2b739),
    (0x2b740, 0x2b81d), (0x2b820, 0x2cea1), (0x2ceb0, 0x2ebe0),
    (0x2ebf0, 0x2ee5d), (0x2f800, 0x2fa1d), (0x30000, 0x3134a),
    (0x31350, 0x323af),
)) + "]")


def han_count(text):
    return len(_HAN.findall(text))


def manuscript(prompt, text):
    if not isinstance(text, str) or not text.strip():
        raise ValueError("缺少正文")
    if "original" not in prompt:
        return text
    before, start, end = prompt["original"], prompt["start"], prompt["end"]
    if type(start) is not int or type(end) is not int or not 0 <= start < end <= len(before):
        raise ValueError("选区越界")
    return before[:start] + text + before[end:]


def _require(ok, message="复核记录字段不完整或类型错误"):
    if not ok:
        raise ValueError(message)


def _unique(rows, field):
    _require(isinstance(rows, list))
    found = {}
    for row in rows:
        _require(isinstance(row, dict) and isinstance(row.get(field), str))
        previous = found.setdefault(row[field], row)
        _require(json.dumps(previous, sort_keys=True, allow_nan=False)
                 == json.dumps(row, sort_keys=True, allow_nan=False), "同一编号出现冲突记录")
    return found


def histories(tasks, rows):
    grouped = {t["id"]: [] for t in tasks}
    for row in _unique(rows, "id").values():
        _require(row["task"] in grouped, "未知任务")
        _require(type(row["attempt"]) is int, "尝试编号应为整数")
        grouped[row["task"]].append(row)
    for attempts in grouped.values():
        attempts.sort(key=lambda r: r["attempt"])
        for i, row in enumerate(attempts):
            _require(row["attempt"] == i + 1 and row["status"] in {
                "success", "timeout", "blocked", "failed", "interrupted", "running", "truncated"
            }, "尝试编号或状态异常")
            _require(i == len(attempts)-1 or row["status"] not in {"success", "blocked", "running"},
                     "任务终态后出现重复调用")
    return grouped


def _form(task, case, ref):
    answer = case["answer"]
    return {"task": task["id"], "output": ref,
            "prose": None, "viewpoint": None, "intent": None,
            "must": [None] * len(answer["must"]),
            "forbid": [None] * len(answer["forbid"]),
            "due": [None] * len(answer["due"]), "reason": "", "issues": []}


def _quote(text, source):
    _require(isinstance(source, dict) and set(source) == {"chapter", "start", "quote"})
    pos, quote = source["start"], source["quote"]
    _require(type(pos) is int and pos >= 0 and isinstance(quote, str) and quote.strip()
             and text.startswith(quote, pos), "引文与原文位置不符")
    _require(type(source["chapter"]) is int and source["chapter"] > 0)


def _adjudicate(case, body, form, check):
    _require(set(check) == set(form) and check["output"] == form["output"], "复核记录与原稿不匹配")
    for k in ("must", "forbid", "due"):
        _require(isinstance(check[k], list) and len(check[k]) == len(form[k]))
    flags = [check["prose"], check["viewpoint"], check["intent"], *check["must"]]
    _require(all(type(f) is bool for f in flags + check["forbid"] + check["due"]))
    blind.validate_text(check["reason"])
    _require(isinstance(check["issues"], list))
    counts = Counter()
    seen = set()
    for issue in check["issues"]:
        _require(isinstance(issue, dict) and set(issue) == {"prior", "current", "kind", "reason", "decision"})
        _require(issue["kind"] in ("knowledge", "other") and
                 issue["decision"] in ("pending", "confirmed", "cleared") and
                 isinstance(issue["reason"], str) and issue["reason"].strip())
        blind.validate_text(issue["reason"])
        prior, current = issue["prior"], issue["current"]
        if prior is not None:
            context = case["prompt"]["context"]
            _quote(context, prior)
            if context.startswith("第"):
                line = context[:prior["start"]].split("\n")[-1]
                _require(line.startswith(f"第{prior['chapter']}章　") and "\n" not in prior["quote"],
                         "前文章号与引文位置不符")
            _require(prior["chapter"] < case["chapter"], "前文证据不能来自未来")
        if current is not None:
            _quote(body, current)
            _require(current["chapter"] == case["chapter"], "当章证据章号不匹配")
        decision = issue["decision"]
        if prior is None or current is None:
            _require(decision == "pending", "证据不足只能待核对")
        else:
            location = (prior["start"], current["start"])
            _require(location not in seen, "同一处矛盾不可重复计数")
            seen.add(location)
        counts[decision] += 1
        if decision == "confirmed" and issue["kind"] == "knowledge":
            counts["knowledge"] += 1
    return {"requirements": all(flags) and not any(check["forbid"]),
            "fulfilled": sum(check["due"]), **counts}


def _ratio(n, d):
    return n / d if d else None


def summarize(tasks):
    planned = len(tasks)
    drafts = [r for r in tasks if r["status"] == "success"]
    reviewed = [r for r in drafts if "requirements" in r]
    pending = sum(r["lengthOk"] and "requirements" not in r for r in drafts)
    done = sum(r["complete"] is True for r in reviewed)
    first = sum(r["complete"] is True and r["attempts"] == 1 for r in reviewed)
    first_pending = any(r["attempts"] == 1 and r["complete"] is None for r in drafts)
    han = sum(r["han"] for r in reviewed)
    due = sum(r["due"] for r in reviewed)
    confirmed = sum(r.get("confirmed", 0) for r in reviewed)
    pairs = Counter(r["pair"] for r in drafts)
    total_pairs = len({r["pair"] for r in tasks})
    paired = sum(n == 2 for n in pairs.values())
    attempts = Counter()
    for r in tasks:
        attempts.update(r["outcomes"])
    elapsed = [ms for r in tasks for ms in r["elapsedMs"]]
    return {
        "timedAttempts": len(elapsed), "meanElapsedMs": _ratio(sum(elapsed), len(elapsed)),
        "knownInputTokens": sum(r["knownInputTokens"] for r in tasks),
        "planned": planned, "attempts": sum(attempts.values()), "outcomes": dict(attempts),
        "retries": sum(max(0, r["attempts"]-1) for r in tasks),
        "unstarted": sum(not r["attempts"] for r in tasks),
        "firstGenerated": sum(r["attempts"] == 1 for r in drafts), "generated": len(drafts),
        "lengthOk": sum(r["lengthOk"] for r in drafts),
        "reviewed": len(reviewed), "pendingChecks": len(drafts)-len(reviewed),
        "firstConfirmed": first, "confirmedComplete": done,
        "firstCompletionRate": None if first_pending else _ratio(first, planned),
        "completionRate": None if pending else _ratio(done, planned),
        "eligiblePairs": paired, "plannedPairs": total_pairs, "pairRate": _ratio(paired, total_pairs),
        "reviewedHan": han, "contradictions": confirmed, "per10kHan": _ratio(10000 * confirmed, han),
        "knowledgeLeaks": sum(r.get("knowledge", 0) for r in reviewed),
        "pendingIssues": sum(r.get("pending", 0) for r in reviewed),
        "due": due, "duePlanned": sum(r["due"] for r in tasks),
        "fulfillmentRate": _ratio(sum(r["fulfilled"] for r in reviewed), due),
        "knownMicroCny": sum(r["knownMicroCny"] for r in tasks),
        "unknownCost": sum(r["unknownCost"] for r in tasks),
        "knownOutputTokens": sum(r["knownOutputTokens"] for r in tasks),
    }


def evaluate(tasks, rows, cases, load_text, checks):
    """Return aggregate, eligible anonymous sources and private audit forms."""
    history = histories(tasks, rows)
    audits = _unique(checks, "task")
    details, forms, manuscripts = [], [], {}
    for task in tasks:
        attempts = history[task["id"]]
        case = cases[task["case"]]
        usage = [(a.get("result") or {}).get("usage", {}) for a in attempts]
        times = [u.get("attempt", {}).get("elapsedMs") for u in usage]
        row = {**task, "attempts": len(attempts),
               "elapsedMs": [ms for ms in times if ms is not None],
               "knownInputTokens": sum(u.get("inputTokens", 0) for u in usage),
               "status": attempts[-1]["status"] if attempts else "unstarted",
               "outcomes": [a["status"] for a in attempts],
               "knownMicroCny": sum(a["cost"] or 0 for a in attempts),
               "unknownCost": sum(a["cost"] is None for a in attempts),
               "knownOutputTokens": sum(a["output"] or 0 for a in attempts),
               "due": len(case["answer"]["due"])}
        details.append(row)
        if row["status"] != "success":
            continue
        ref = attempts[-1]["result"]["outputRef"]
        prompt = case["prompt"]
        body = manuscript(prompt, load_text(ref))
        n = han_count(body)
        length_ok = prompt["minHan"] <= n <= prompt["maxHan"]
        row.update(han=n, nonSpace=sum(not ch.isspace() for ch in body),
                   lengthOk=length_ok, complete=None if length_ok else False, outputRef=ref)
        form = _form(task, case, ref)
        forms.append(form)
        if task["id"] in audits:
            row.update(_adjudicate(case, body, form, audits.pop(task["id"])))
            row["complete"] = length_ok and row["requirements"]
        pair = manuscripts.setdefault(task["pair"], {"id": task["pair"], "review": case["review"]})
        _require(task["group"] not in pair, "同组任务重复")
        pair[task["group"]] = body
    _require(not audits, "无成功原稿或复核编号未知")
    pairs = [v for v in manuscripts.values() if "left" in v and "right" in v]
    summary = {"overall": summarize(details), "tasks": details}
    for name in ("story", "role", "group"):
        summary[name] = {}
        for k in sorted({r[name] for r in details}):
            stats = summarize([r for r in details if r[name] == k])
            if name == "group":
                for field in ("pairRate", "plannedPairs", "eligiblePairs"):
                    del stats[field]
            summary[name][k] = stats
    return summary, pairs, forms
