"""Versioned S5 fixtures. Only the prompt belongs in the generation request."""

import json
from pathlib import Path
import re

from blind import validate_text
from scoring import han_count, manuscript

_ROOT = Path(__file__).parent
_CASE = {
    "id", "version", "story", "title", "split", "genre", "origin", "chapter",
    "role", "prompt", "answer", "review",
}
_PROMPT_TEXT = {"instruction", "setting", "time", "viewpoint", "context"}
_ANSWER = {"must", "forbid", "allow", "anchors", "memory", "due", "later"}
_DIMENSIONS = {"pace", "character", "language", "emotion", "originality", "ending"}
_SPLITS = {"public", "dev", "calibration", "holdout"}
_GENRES = {"悬疑", "幻想", "现实情感"}
_METADATA = re.compile(
    r"第([0-9]+)章|校准组|留出组|开发组|公开回归|盲评|模型|标准答案|评委|实验组"
    r"|holdout|calibration|public|dev|model|hidden|reasoning|answer|canary",
    re.IGNORECASE,
)


def _require(ok, message):
    if not ok:
        raise ValueError(message)


def _keys(value, fields):
    _require(isinstance(value, dict) and value.keys() == fields, "字段缺失或包含未声明的字段")


def _texts(values, *, empty=False):
    _require(isinstance(values, list) and (empty or values), "需提供文本列表")
    for value in values:
        validate_text(value)
    _require(len(set(values)) == len(values), "列表内容重复")


def _unique(pairs):
    result = {}
    for key, value in pairs:
        _require(key not in result, "样本含重复字段")
        result[key] = value
    return result


def _read(name: str):
    path = _ROOT / name
    _require(not path.is_symlink() and path.is_file() and path.stat().st_nlink == 1,
             "样本必须为仓库内独立文件")
    return json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=_unique)


def _rubric(rubric):
    _keys(rubric, {"version", "purpose", "protocol", "dimensions"})
    validate_text(rubric["version"])
    validate_text(rubric["purpose"])
    protocol = rubric["protocol"]
    _keys(protocol, {"freeze", "task", "consistency", "quality", "editor", "reader", "order", "report"})
    for text in protocol.values():
        validate_text(text)
    _keys(rubric["dimensions"], _DIMENSIONS)
    for scale in rubric["dimensions"].values():
        _keys(scale, {"name", "1", "3", "5"})
        _texts(list(scale.values()))
        _require(all(han_count(line) for line in scale.values()), "量表需提供中文名称和锚点")


def _materials(case):
    edit = case["role"] == "edit"
    prompt, answer, review = case["prompt"], case["answer"], case["review"]
    _keys(prompt, _PROMPT_TEXT | {"required", "optional", "minHan", "maxHan"}
          | ({"original", "start", "end"} if edit else set()))
    _keys(review, {"background", "questions"})
    _keys(answer, _ANSWER | {"probes"} | ({"selected", "preserve"} if edit else set()))
    for key in _ANSWER:
        _texts(answer[key], empty=key in {"due", "later"})
    _require(not set(answer["due"]).intersection(answer["later"]), "同一伏笔不能既到期又未到期")
    low, high = prompt["minHan"], prompt["maxHan"]
    _require(type(low) is int and type(high) is int and 0 < low <= high, "汉字数范围无效")
    _texts(prompt["required"])
    _texts(prompt["optional"])
    _require(not set(prompt["required"]).intersection(prompt["optional"]), "必读材料与干扰项重复")
    _texts(review["questions"])
    visible = [*(prompt[key] for key in _PROMPT_TEXT), *prompt["required"], *prompt["optional"],
               review["background"], *review["questions"]]
    if edit:
        original = validate_text(prompt["original"])
        start, end = prompt["start"], prompt["end"]
        _require(type(start) is int and type(end) is int and 0 < start < end < len(original),
                 "改稿必须给出两侧有原文的精确选区")
        _require(answer["selected"] == original[start:end]
                 and answer["preserve"] == [original[:start], original[end:]],
                 "选区或两侧保留内容与原稿不一致")
        _require(original in review["background"] and answer["selected"] in review["background"],
                 "改稿盲评缺少原文或选区")
        visible.append(original)

    for text in visible:
        for marker in _METADATA.finditer(validate_text(text)):
            chapter = marker.group(1)
            _require(chapter and int(chapter) < case["chapter"], "题面含身份、内部标记或未来章节")
    context = prompt["context"]
    previous = 0
    for line in context.split("\n"):
        match = re.fullmatch(r"第([1-9][0-9]*)章　(.+)", line)
        _require(match and previous < int(match[1]) < case["chapter"], "前文章次或格式不符")
        previous = int(match[1])
    for anchor in answer["anchors"]:
        _require("\n" not in anchor and context.count(anchor) == 1, "前文引句必须可唯一定位")

    # Author constraints can also appear in the key. Private adjudications
    # and control sentences must never become hints, even on another case.
    private = [text for field in _ANSWER - {"anchors"} for text in answer[field]]
    probes = answer["probes"]
    _require(isinstance(probes, list) and probes, "缺少正反例对照")
    for probe in probes:
        _keys(probe, {"kind", "anchor", "bad", "good", "reason"})
        _texts(list(probe.values()))
        _require(probe["anchor"] in answer["anchors"], "对照缺少可复核的原文")
        private.extend([probe["bad"], probe["good"], probe["reason"]])
    return visible, private


def validate(cases: list[dict], rubric: dict) -> None:
    """Validate the complete frozen set before selecting any run subset."""
    _rubric(rubric)
    _require(isinstance(cases, list) and cases, "缺少样本")
    ids, stories, splits, controls = set(), {}, {}, set()
    visible, private = [], []
    for case in cases:
        _keys(case, _CASE)
        for key in _CASE - {"chapter", "prompt", "answer", "review"}:
            validate_text(case[key])
        for key in ("id", "story"):
            _require(re.fullmatch(r"[a-z][a-z0-9-]*", case[key]), "题号和故事编号格式无效")
        _require(case["id"] not in ids, "题号重复")
        ids.add(case["id"])
        split, story, genre = case["split"], case["story"], case["genre"]
        _require(split in _SPLITS and genre in _GENRES and case["role"] in {"write", "edit"},
                 "未知用途、题材或角色")
        _require(type(case["chapter"]) is int and case["chapter"] > 1, "章号无效")
        _require(story != "ferry" or split == "public", "渡口只能作为公开回归")
        details = (case["title"], split, genre, case["origin"])
        _require(stories.setdefault(story, details) == details, "同一故事的分组或来源不一致")
        public_text, key_text = _materials(case)
        visible.extend(public_text)
        private.extend(key_text)
        # Also catch renamed copies carrying a shared title or chapter.
        for fragment in [case["title"], *case["prompt"]["context"].splitlines()]:
            _require(splits.setdefault(fragment, split) == split, "同一故事材料不得跨组")
        controls.update(p["kind"] for p in case["answer"]["probes"])
    _require(not any(line in field for field in visible for line in private), "题面或盲评泄露评分答案")
    _require(not any(code in field for field in visible for code in ids | stories.keys()),
             "题面或盲评泄露内部编号")
    _require({v[1] for v in stories.values()} == _SPLITS and
             {v[2] for v in stories.values()} == _GENRES, "故事分组或题材覆盖不足")
    _require({"knowledge", "early-testimony", "late-testimony", "transfer", "namesake",
              "memory", "partial-negation", "not-due"} <= controls, "缺少一致性审查对照")


def load_samples() -> tuple[list[dict], dict]:
    cases, rubric = _read("corpus.json"), _read("rubric.json")
    validate(cases, rubric)
    return cases, rubric


def load_drafts(cases: list[dict]) -> dict[str, list[str]]:
    """Read the two offline responses per case. Edits contain only replacements."""
    drafts = _read("drafts.json")
    _keys(drafts, {case["id"] for case in cases})
    for case in cases:
        prompt, pair = case["prompt"], drafts[case["id"]]
        _texts(pair)
        _require(len(pair) == 2, "每题需要两篇不同的离线样稿")
        for draft in pair:
            body = manuscript(prompt, draft)
            _require(prompt["minHan"] <= han_count(body) <= prompt["maxHan"],
                     "离线样稿未达到题面字数范围")
    return drafts
