"""Recompute the offline recovery comparison in schedule order. Times are µs."""

import hashlib
import json
import re
from statistics import median


_TIMES = ("openUs", "statusUs", "restoreUs", "throughRestoreUs", "nextUs", "totalUs")
_COUNTS = (
    "workCommits", "journalCommits", "commits", "progressWrites", "progressRows",
    "verifiedFrames", "verifiedUnits", "calls", "tools", "automatic",
)
_SIZES = (
    "progressBytes", "progressWriteBytes", "workBytes", "journalBytes", "persistedBytes",
    "workWalBeforeBytes", "workWalAfterBytes", "workWalGrowthBytes",
)
_METRICS = _TIMES + _COUNTS + _SIZES
_STEPS = (2, 40, 112)
_ROUNDS = 6


def _require(ok, reason):
    if not ok:
        raise ValueError(f"paired measurement: {reason}")


def _effects(turns, source):
    # Derive the answer, exact source, ordered references and preserved chapter
    # independently of both workers. Only the actual views and wire hashes are
    # compared directly across the two builds.
    log = dict(attempts=turns + 1, tools=turns, result="answer", text="已核对。", consumed=[])
    refs = [f"lead/e{i}-1" for i in range(1, turns + 1)]
    expected = [log, refs, source, "潮声里林舟正要开口说。灯火未灭。"]
    raw = json.dumps(expected, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(raw.encode()).hexdigest()


def _check(row, run, turns, schema):
    label = f"round {run}, turns {turns}, format {schema}"
    _require(isinstance(row, dict), label)
    legacy = schema == 10
    for field in ("round", "turns", "format", *_METRICS):
        if legacy and field == "progressRows":
            _require(field in row and row[field] is None, f"{label}: {field}")
            continue
        value = row.get(field)
        _require(type(value) is int and abs(value) < 2**63, f"{label}: {field}")
        if field != "workWalGrowthBytes":
            _require(value >= 0, f"{label}: negative {field}")
    for field in ("sample", "views", "wires", "effects"):
        value = row.get(field)
        _require(isinstance(value, str) and re.fullmatch("[0-9a-f]{64}", value), f"{label}: {field}")
    source = "、".join(f"检索{i}" for i in range(turns)).ljust(510, "雾")
    expected = {
        "round": run, "turns": turns, "format": schema, "phase": "answered",
        "calls": turns + 1, "tools": turns, "automatic": 0, "answer": "已核对。",
        "effects": _effects(turns, source),
        "workCommits": turns * 4, "journalCommits": turns * 3 if legacy else 0,
        "commits": turns * (7 if legacy else 4),
        "progressWrites": turns * (3 if legacy else 4),
        "progressRows": None if legacy else 1,
        "verifiedFrames": turns if legacy else 0,
        "verifiedUnits": (turns - 1) * len(source) if legacy else 0,
        "throughRestoreUs": row["openUs"] + row["statusUs"] + row["restoreUs"],
        "totalUs": row["throughRestoreUs"] + row["nextUs"],
        "persistedBytes": row["workBytes"] + row["journalBytes"],
        "workWalGrowthBytes": row["workWalAfterBytes"] - row["workWalBeforeBytes"],
    }
    for key, value in expected.items():
        _require(row.get(key) == value, f"{label}: inconsistent {key}")
    _require(all(row[k] > 0 for k in _TIMES), f"{label}: empty interval")
    _require((row["journalBytes"] > 0) == legacy, f"{label}: journal")
    _require(row["workBytes"] > 0 and row["workBytes"] % 512 == 0
             and row["journalBytes"] % 512 == 0, f"{label}: SQLite sizes")
    file_size = row["journalBytes"] if legacy else row["workBytes"]
    _require(0 < row["progressBytes"] < file_size
             and row["progressWriteBytes"] > row["progressBytes"], f"{label}: progress")


def _spread(values):
    return {"min": min(values), "median": median(values), "max": max(values)}


def _summary(samples):
    return {
        field: None if samples[0][field] is None else _spread([r[field] for r in samples])
        for field in _METRICS
    }


def validate(rows):
    """Fail on incomplete or inequivalent samples. Report the decision separately."""
    agenda = [
        (run, n, schema)
        for run in range(1, _ROUNDS + 1)
        for n in _STEPS
        for schema in ((10, 11) if run % 2 else (11, 10))
    ]
    _require(isinstance(rows, (list, tuple)) and len(rows) == len(agenda), "need 36 rows")
    groups = {n: {10: [], 11: []} for n in _STEPS}
    seen = set()
    for row, (run, n, schema) in zip(rows, agenda):
        _check(row, run, n, schema)
        _require(row["sample"] not in seen, "reused site")
        seen.add(row["sample"])
        groups[n][schema].append(row)

    workloads = {}
    for n, group in groups.items():
        legacy, candidate = group[10], group[11]
        for field in ("views", "wires", "effects"):
            _require(len({r[field] for r in legacy + candidate}) == 1, f"{n}: unequal {field}")
        old, new = _summary(legacy), _summary(candidate)
        saved = [a["totalUs"] - b["totalUs"] for a, b in zip(legacy, candidate)]
        baseline = old["totalUs"]["median"]
        elapsed = new["totalUs"]["median"]
        workloads[str(n)] = {
            "S1": old, "S2": new, "pairs": len(saved),
            "wins": sum(delta > 0 for delta in saved),
            "savingsPct": round(100 * (baseline - elapsed) / baseline, 4),
            "pairedDeltaUs": _spread(saved), "pairedSavingsUs": saved,
        }

    # Compare unrounded medians. Equal elapsed times do not count as wins.
    long_run = workloads["112"]
    threshold = {"turns": 112, "minimumSavingsPct": 20, "minimumWins": 5}
    passed = (long_run["wins"] >= threshold["minimumWins"] and
              long_run["S2"]["totalUs"]["median"] * 100 <=
              long_run["S1"]["totalUs"]["median"] * (100 - threshold["minimumSavingsPct"]))
    return {"threshold": threshold, "workloads": workloads, "passed": passed}
