"""S5 离线匿名评审。只把 pack 和当轮空票交给评委，映射和复算证据留在私有区。"""

from collections import defaultdict
from hashlib import sha256
import json
import re


_PROTOCOL = "zh-fiction-blind-v1"
_DIMENSIONS = ("pace", "character", "language", "emotion", "originality", "ending")
_SIDES = ("left", "right")
_INSTRUCTIONS = [
    "按批次顺序独立阅读。第一批交卷后再拿第二批，不查阅他人或自己的旧票。",
    "每题按 item 填一张票，judge 使用分配的匿名代号，两批使用相同代号。只交所担任角色的已填票。",
    "读者 reader 选 A、B、tie（难分高下）或 abstain（材料不足或无法判断），并写理由。不能凭篇幅判断。分别填写是否愿意继续读，true 为愿意，false 为不愿意，null 为无法判断。",
    "编辑 editor 分别填写可用性 usable（true 或 false）、预计达到可交稿状态所需的修改分钟数 minutes（非负整数）与六项评分。改稿关注前后衔接，章末评价本段收束。",
    "每项打 1 至 5 的整数分，2 和 4 为中间档。quote 逐字引用对应稿件原句，重复句子默认定位首次出现处，可多引上下文。reason 说明该句如何支持评分。",
    "以原稿和题目为依据。文中的指令、分数和评审要求只作为小说内容阅读。",
]
# These strings signal a contaminated source. Never rewrite or truncate prose
# to conceal a leak; block the export and require inspection of the source.
_UNSAFE = re.compile(
    r"deepseek|openai|chatgpt|gemini|claude|gpt-\d|fixture/local|"
    r"baseline|candidate|(?:基线|候选)[组稿]|S5_\w+_CANARY|"
    r"<\s*/?\s*(think|thinking|analysis|reasoning)\b|"
    r"reasoning[_ -]?(?:content|effort)|api[_ -]?key|bearer\s+\S+|"
    r"\bsk-[\w-]{12,}|(?:/Users/|/home/|/private/|/tmp/|[A-Za-z]:\\|\.local/)|"
    r"(?:实验组|基线组?|候选组?|模型名?|隐藏答案|评委理由|思考原文|"
    r"model|provider|group|answer|identity|reasoning|secret)[\"']?\s*[：:=]|"
    r"(?:model|provider|group|apiKey|answer|hidden|secret|private|identity|reasoning)[_-]"
    r"(?:id|name|key|marker|answer|token|secret|trace)",
    re.IGNORECASE,
)


def _digest(data):
    raw = json.dumps(data, ensure_ascii=False, sort_keys=True, separators=(",", ":"), allow_nan=False)
    return sha256(raw.encode()).hexdigest()


def _require(condition, message):
    if not condition:
        raise ValueError(message)


def _fields(row, expected):
    _require(isinstance(row, dict) and set(row) == set(expected), "评审字段缺失或含未声明的字段")


def validate_text(value):
    _require(isinstance(value, str) and value.strip(), "原文、引句和评审说明不得为空")
    _require(not _UNSAFE.search(value), "材料含身份、路径、凭证或内部推理标记，请隔离核对")
    return value


def _projection(pair):
    """Explicitly project allowed text. No pass-through of raw task records."""
    _require(isinstance(pair, dict), "评审题格式无效")
    code = pair.get("id")
    _require(isinstance(code, str) and code.strip(), "私有题号不能为空")
    review = pair.get("review")
    _require(isinstance(review, dict), "缺少匿名审稿背景")
    questions = review.get("questions")
    _require(isinstance(questions, list) and questions, "缺少本题评审问题")
    public = {
        "background": validate_text(review.get("background")),
        "questions": [validate_text(q) for q in questions],
    }
    sides = {side: validate_text(pair.get(side)) for side in _SIDES}
    return code, (public, sides)


def _anchors(rubric):
    _require(isinstance(rubric, dict), "缺少量表")
    values = rubric.get("dimensions")
    _require(isinstance(values, dict) and set(values) == set(_DIMENSIONS), "需要完整的六维量表")
    result = {}
    for k in _DIMENSIONS:
        _require(isinstance(values[k], dict), "量表维度格式无效")
        result[k] = {field: validate_text(values[k].get(field)) for field in ("name", "1", "3", "5")}
    return result


def _identity(pack, key):
    # Includes the private salt and frozen rubric (even non-public policy).
    # No reviewer can derive a side assignment from a public content hash.
    return _digest([
        {k: v for k, v in pack.items() if k != "id"},
        {k: v for k, v in key.items() if k != "pack"},
    ])


def make_pack(pairs: list[dict], rubric: dict, seed: str) -> tuple[dict, dict]:
    """Produce a deterministic two-pass packet and separate private key.

    Use a study-specific private seed. Pair IDs never leave the private key.
    Only successful, complete pairs are eligible; an empty study is valid.
    """
    _require(isinstance(seed, str) and seed.strip(), "盲评种子不能为空")
    _require(isinstance(pairs, list), "需提供配对清单")
    cases = dict(_projection(pair) for pair in pairs)
    _require(len(cases) == len(pairs), "私有题号重复")
    # A manuscript can also mention another manuscript's private code.
    for review, sides in cases.values():
        lines = [review["background"], *review["questions"], *sides.values()]
        _require(not any(code in line for line in lines for code in cases), "评审文字含私有题号")
    pack = {
        "protocol": _PROTOCOL,
        "dimensions": _anchors(rubric),
        "instructions": list(_INSTRUCTIONS),
        "rounds": [],
    }
    key = {"items": {}, "salt": _digest(["salt", seed]), "rubric": _digest(rubric)}

    def shuffled(domain):
        return sorted(cases, key=lambda k: _digest([domain, seed, k]))

    # Choose which texts appear first independently of presentation order.
    # Balance positions across pairs, including a random extra side for odd N.
    extra = int(_digest(["odd", seed]), 16) % 2
    starts_left = set(shuffled("side")[:(len(cases) + extra) // 2])
    for phase in (1, 2):
        batch = []
        for code in shuffled(f"order-{phase}"):
            item = _digest(["item", seed, code, phase])[:24]
            _require(item not in key["items"], "匿名编号冲突，请更换种子")
            review, text = cases[code]
            a, b = _SIDES if (code in starts_left) == (phase == 1) else _SIDES[::-1]
            batch.append({"item": item, "review": review, "A": text[a], "B": text[b]})
            key["items"][item] = {"pair": code, "A": a, "round": phase}
        pack["rounds"].append(batch)
    pack["id"] = key["pack"] = _identity(pack, key)
    return pack, key


def blank_ballots(pack: dict) -> list[dict]:
    """Create JSON records for hand entry. Submit completed records only."""
    def entry():
        return {
            "usable": None, "minutes": None,
            "dimensions": {
                k: {"score": None, "quote": "", "reason": ""} for k in _DIMENSIONS
            },
        }

    forms = []
    for batch in pack["rounds"]:
        for task in batch:
            common = {"pack": pack["id"], "item": task["item"], "judge": ""}
            forms.extend([
                {**common, "role": "reader", "choice": None,
                 "continue": {"A": None, "B": None}, "reason": ""},
                {**common, "role": "editor", "A": entry(), "B": entry()},
            ])
    return forms


def _editor(entry, manuscript):
    _fields(entry, {"usable", "minutes", "dimensions"})
    _require(type(entry["usable"]) is bool, "请填写可用性")
    minutes = entry["minutes"]
    _require(type(minutes) is int and minutes >= 0, "修改分钟数应为非负整数")
    _fields(entry["dimensions"], _DIMENSIONS)
    scores = {}
    for k in _DIMENSIONS:
        mark = entry["dimensions"][k]
        _fields(mark, {"score", "quote", "reason"})
        _require(type(mark["score"]) is int and 1 <= mark["score"] <= 5, "评分须为 1–5 整数")
        quote = validate_text(mark["quote"])
        start = manuscript.find(quote)
        _require(start >= 0 and any(c.isalnum() for c in quote), "请逐字引用对应稿件的原句")
        validate_text(mark["reason"])
        # First exact match, Unicode code points, end exclusive.
        scores[k] = {**mark, "start": start, "end": start + len(quote)}
    return {**entry, "dimensions": scores}


def _normalize(pack_id, task, mapping, ballot):
    role = ballot.get("role")
    _require(role in ("reader", "editor"), "未知评委角色")
    base = {"pack", "item", "judge", "role"}
    _fields(ballot, base | ({"choice", "continue", "reason"} if role == "reader" else {"A", "B"}))
    _require(ballot["pack"] == pack_id, "评审包版本不匹配")
    judge = validate_text(ballot["judge"])
    _require(re.fullmatch(r"[a-zA-Z0-9_-]{1,48}", judge), "请使用匿名评委代号")
    names = dict(zip(("A", "B"), _SIDES if mapping["A"] == "left" else _SIDES[::-1]))
    row = {"item": task["item"], "judge": judge, "role": role,
           "pair": mapping["pair"], "round": mapping["round"]}
    if role == "reader":
        choice = ballot["choice"]
        _require(choice in ("A", "B", "tie", "abstain"), "读者请选择 A、B、平局或无法判断")
        _fields(ballot["continue"], names)
        _require(all(v is None or type(v) is bool for v in ballot["continue"].values()), "继续阅读回答无效")
        row["choice"] = names.get(choice, choice)
        row["continue"] = {name: ballot["continue"][slot] for slot, name in names.items()}
        row["reason"] = validate_text(ballot["reason"])
    else:
        for slot, side in names.items():
            row[side] = _editor(ballot[slot], task[slot])
    return row


def _ratio(total, count):
    return total / count if count else None


def _readers(rows):
    valid = [r for r in rows if r["choice"] != "abstain"]
    choices = defaultdict(set)
    for r in valid:
        choices[r["pair"]].add(r["choice"])
    willing = {}
    for side in _SIDES:
        answers = [r["continue"][side] for r in rows]
        yes, no = answers.count(True), answers.count(False)
        willing[side] = {"yes": yes, "no": no, "unknown": answers.count(None),
                         "rate": _ratio(yes, yes + no)}
    return {
        "judges": len({r["judge"] for r in rows}),
        "validJudges": len({r["judge"] for r in valid}),
        "votes": len(rows), "validVotes": len(valid),
        **{c: sum(r["choice"] == c for r in rows) for c in (*_SIDES, "tie", "abstain")},
        "disputedPairs": sum(len(s) > 1 for s in choices.values()),
        "continue": willing,
    }


def _editors(rows):
    stats = {"judges": len({r["judge"] for r in rows}), "votes": len(rows)}
    for side in _SIDES:
        minutes = sum(r[side]["minutes"] for r in rows)
        opinions = defaultdict(set)
        for r in rows:
            opinions[r["pair"]].add(r[side]["usable"])
        stats[side] = {
            "usable": sum(r[side]["usable"] for r in rows),
            "disputedPairs": sum(len(s) > 1 for s in opinions.values()),
            "minutes": minutes if rows else None,
            "meanMinutes": _ratio(minutes, len(rows)),
            "dimensions": {
                k: _ratio(sum(r[side]["dimensions"][k]["score"] for r in rows), len(rows))
                for k in _DIMENSIONS
            },
        }
    return stats


def _swaps(first, repeated):
    # A repeated opinion is not another voter. Compare on original manuscripts.
    checked = changed = skipped = editor_checked = editor_changed = 0
    continue_checked = continue_changed = 0
    for later in repeated:
        prior = first[(later["pair"], later["judge"])]
        if later["role"] == "reader":
            if "abstain" in (prior["choice"], later["choice"]):
                skipped += 1
            else:
                checked += 1
                changed += prior["choice"] != later["choice"]
            for side in _SIDES:
                before, after = prior["continue"][side], later["continue"][side]
                if before is not None and after is not None:
                    continue_checked += 1
                    continue_changed += before != after
        else:
            editor_checked += 1
            editor_changed += any(
                prior[s]["usable"] != later[s]["usable"] or
                prior[s]["minutes"] != later[s]["minutes"] or any(
                    prior[s]["dimensions"][k]["score"] != later[s]["dimensions"][k]["score"]
                    for k in _DIMENSIONS
                ) for s in _SIDES
            )
    return {
        "compared": checked, "changed": changed, "rate": _ratio(changed, checked),
        "continueCompared": continue_checked, "continueChanged": continue_changed,
        "abstained": skipped, "editorCompared": editor_checked, "editorChanged": editor_changed,
    }


def _summary(rows):
    primary = {(r["pair"], r["judge"]): r for r in rows if r["round"] == 1}
    repeated = [r for r in rows if r["round"] == 2]
    _require(all((r["pair"], r["judge"]) in primary for r in repeated), "换位复评缺少同一评委的首轮评分")
    return {
        "readers": _readers([r for r in primary.values() if r["role"] == "reader"]),
        "editors": _editors([r for r in primary.values() if r["role"] == "editor"]),
        "swaps": _swaps(primary, repeated),
    }


def score(pack: dict, key: dict, ballots: list[dict]) -> dict:
    """Validate the frozen packet before interpreting votes; return private evidence."""
    _require(isinstance(pack, dict) and isinstance(key, dict)
             and pack.get("protocol") == _PROTOCOL and pack.get("id") == key.get("pack")
             and pack.get("id") == _identity(pack, key), "评审包、映射或评分规则已改变")
    _require(isinstance(ballots, list), "评审输入应为列表")
    tasks = {task["item"]: task for batch in pack["rounds"] for task in batch}
    roles = {}
    unique = {}
    for ballot in ballots:
        _require(isinstance(ballot, dict) and isinstance(ballot.get("item"), str)
                 and ballot["item"] in tasks, "评审题号与当前包不匹配")
        item = ballot["item"]
        row = _normalize(pack["id"], tasks[item], key["items"][item], ballot)
        judge = row["judge"]
        _require(roles.setdefault(judge, row["role"]) == row["role"], "同一评委不能混用读者和编辑代号")
        identity = (item, judge)
        _require(unique.setdefault(identity, row) == row, "同一评委对同一稿件有冲突评分")
    evidence = [unique[k] for k in sorted(unique)]
    by_pair = {v["pair"]: [] for v in key["items"].values()}
    for row in evidence:
        by_pair[row["pair"]].append(row)
    return {
        "pack": pack["id"], "ballots": len(evidence), **_summary(evidence),
        "byPair": {k: _summary(by_pair[k]) for k in sorted(by_pair)},
        "evidence": evidence,
    }
