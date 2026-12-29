"""离线手算与污染、篡改、重复导入反例。不使用模型或任何工作区。"""

from copy import deepcopy
import json
import unittest

import blind


DIMS = ("pace", "character", "language", "emotion", "originality", "ending")
RUBRIC = {
    "version": "量表第一版",
    "dimensions": {k: {"name": k, "1": "低", "3": "中", "5": "高", "private": "不公开"}
                   for k in DIMS},
}
PAIRS = [
    {
        "id": f"case-{i}",
        "review": {"background": "渡口的傍晚。", "questions": ["船开了吗？"],
                   "answer": "hidden_answer", "trace": "reasoning_content"},
        "left": f"第{i}夜𠀀。水涨了。", "right": f"第{i}夜𠀀。船靠岸了。",
        "group": "基线组", "model": "DeepSeek", "path": "/Users/name", "secret": "api_key",
    }
    for i in range(5)
]


class BlindTest(unittest.TestCase):
    def setUp(self):
        self.pack, self.key = blind.make_pack(PAIRS, RUBRIC, "本地种子")
        self.forms = blind.blank_ballots(self.pack)

    def form(self, role, judge, pair="case-0", phase=1):
        item, = [k for k, v in self.key["items"].items()
                 if v["pair"] == pair and v["round"] == phase]
        form, = [f for f in self.forms if f["item"] == item and f["role"] == role]
        a = self.key["items"][item]["A"]
        slots = {a: "A", ("left" if a == "right" else "right"): "B"}
        return {**deepcopy(form), "judge": judge}, slots

    def reader(self, judge, vote, phase=1, pair="case-0", willing=(True, False)):
        form, slots = self.form("reader", judge, pair, phase)
        form["choice"] = slots.get(vote, vote)
        form["continue"] = {slots["left"]: willing[0], slots["right"]: willing[1]}
        form["reason"] = "渡口有了动静。"
        return form

    def editor(self, judge, score, minutes, phase=1):
        form, slots = self.form("editor", judge, phase=phase)
        for side, quote in (("left", "水涨了。"), ("right", "船靠岸了。")):
            entry = form[slots[side]]
            entry.update(usable=score > 3, minutes=minutes)
            for k, mark in entry["dimensions"].items():
                mark.update(score=(3 if k == "pace" else score), quote=quote, reason="交代了变化。")
        return form

    def score(self, *ballots):
        return blind.score(self.pack, self.key, list(ballots))

    def test_reproducible_anonymous_projection(self):
        public = json.dumps([self.pack, self.forms], ensure_ascii=False)
        for marker in ("case-", "hidden_answer", "reasoning_content", "基线组", "DeepSeek",
                       "/Users", "api_key", "不公开", "本地种子", "left", "right"):
            self.assertNotIn(marker, public)
        self.assertEqual(blind.make_pack(PAIRS[::-1], RUBRIC, "本地种子"), (self.pack, self.key))
        other, _ = blind.make_pack(PAIRS, RUBRIC, "另一种子")
        self.assertNotEqual(self.pack["id"], other["id"])
        self.assertEqual(len(self.forms), len(PAIRS) * 4)
        self.assertEqual(len(self.key["items"]), len(PAIRS) * 2)
        seen = {}
        for phase, batch in enumerate(self.pack["rounds"], 1):
            first_count = 0
            for task in batch:
                mapping = self.key["items"][task["item"]]
                first_count += mapping["A"] == "left"
                self.assertEqual(mapping["round"], phase)
                if phase == 1:
                    seen[mapping["pair"]] = task
                else:
                    previous = seen[mapping["pair"]]
                    self.assertNotEqual(previous["item"], task["item"])
                    self.assertEqual((previous["A"], previous["B"]), (task["B"], task["A"]))
            self.assertEqual(abs(2 * first_count - len(PAIRS)), 1)

    def test_bad_source_cannot_be_exported(self):
        for text in ("", "case-0：水涨了。", "模型：XX", "DeepSeek", "identity_marker",
                     "S5_CREDENTIAL_CANARY", "S5_REASONING_CANARY", "候选稿", "baseline",
                     "/Users/me", "api_key", "<think>思考", "reasoning_content", "hidden_answer"):
            with self.subTest(text=text), self.assertRaises(ValueError):
                blind.make_pack([{**PAIRS[0], "left": text}], RUBRIC, "x")
        with self.assertRaises(ValueError):
            blind.make_pack(PAIRS + [PAIRS[0]], RUBRIC, "x")
        with self.assertRaises(ValueError):
            blind.make_pack([PAIRS[0], {**PAIRS[1], "right": "case-0"}], RUBRIC, "x")
        with self.assertRaises(ValueError):
            blind.make_pack(PAIRS, {"dimensions": {}}, "x")
        with self.assertRaises(ValueError):
            blind.make_pack(PAIRS, RUBRIC, "")

    def test_reader_counts_do_not_double_with_retest_or_import_order(self):
        votes = [
            self.reader("r1", "left"), self.reader("r2", "right"),
            self.reader("r3", "tie", willing=(False, None)),
            self.reader("r4", "abstain", willing=(None, None)),
            self.reader("r1", "left", phase=2), self.reader("r2", "left", phase=2, willing=(True, True)),
            self.reader("r4", "tie", phase=2), self.reader("r1", "left", pair="case-1"),
        ]
        result = self.score(*votes)
        self.assertEqual(result, self.score(*votes[::-1], *votes))
        self.assertEqual(result["ballots"], 8)
        stats = result["readers"]
        self.assertEqual((stats["judges"], stats["validJudges"], stats["votes"], stats["validVotes"]),
                         (4, 3, 5, 4))
        self.assertEqual([stats[s] for s in ("left", "right", "tie", "abstain", "disputedPairs")],
                         [2, 1, 1, 1, 1])
        self.assertEqual(stats["continue"]["left"], {"yes": 3, "no": 1, "unknown": 1, "rate": .75})
        self.assertEqual(stats["continue"]["right"], {"yes": 0, "no": 3, "unknown": 2, "rate": 0})
        self.assertEqual(result["byPair"]["case-0"]["readers"]["votes"], 4)
        self.assertEqual(result["byPair"]["case-1"]["readers"]["votes"], 1)
        swaps = result["swaps"]
        self.assertEqual((swaps["changed"], swaps["compared"], swaps["rate"], swaps["abstained"]),
                         (1, 2, .5, 1))
        self.assertEqual((swaps["continueCompared"], swaps["continueChanged"]), (4, 1))

    def test_editor_scores_usage_and_verbatim_offsets(self):
        result = self.score(self.editor("e1", 5, 0), self.editor("e2", 2, 10),
                            self.editor("e1", 5, 0, phase=2), self.editor("e2", 3, 10, phase=2))
        stats = result["editors"]
        self.assertEqual((stats["votes"], stats["judges"]), (2, 2))
        self.assertEqual((result["swaps"]["editorCompared"], result["swaps"]["editorChanged"]), (2, 1))
        self.assertEqual(stats["left"], {
            "usable": 1, "disputedPairs": 1, "minutes": 10, "meanMinutes": 5,
            "dimensions": {k: 3 if k == "pace" else 3.5 for k in DIMS},
        })
        for row in result["evidence"]:
            for side in ("left", "right"):
                for mark in row[side]["dimensions"].values():
                    self.assertEqual(PAIRS[0][side][mark["start"]:mark["end"]], mark["quote"])

    def test_missing_not_zero(self):
        self.assertEqual(blind.score(*blind.make_pack([], RUBRIC, "x"), [])["byPair"], {})
        result = self.score()
        self.assertEqual(len(result["byPair"]), 5)
        self.assertIsNone(result["editors"]["left"]["minutes"])
        self.assertIsNone(result["editors"]["right"]["dimensions"]["ending"])
        self.assertIsNone(result["swaps"]["rate"])
        self.assertIsNone(result["readers"]["continue"]["left"]["rate"])
        self.assertEqual(self.score(self.reader("r", "abstain"))["readers"]["validJudges"], 0)

    def test_version_or_mapping_mismatch(self):
        ballot = self.reader("r1", "tie")
        changed = {**RUBRIC, "version": "第二版"}
        new_pack, new_key = blind.make_pack(PAIRS, changed, "本地种子")
        for pack, key in ((new_pack, self.key), (self.pack, new_key), (new_pack, new_key)):
            with self.assertRaises(ValueError):
                blind.score(pack, key, [ballot])
        key = deepcopy(self.key)
        key["items"][ballot["item"]]["pair"] = "incorrect"
        with self.assertRaises(ValueError):
            blind.score(self.pack, key, [])
        self.pack["rounds"][0][0]["A"] = "更换稿件。"
        with self.assertRaises(ValueError):
            self.score()

    def test_invalid_or_conflicting_ballots(self):
        primary = self.reader("r", "left")
        for ballot in (self.reader("r", "tie"), self.reader("other", "right", phase=2),
                       self.editor("r", 3, 2), self.reader("张三", "left"), self.forms[0],
                       {**primary, "item": "缺失"}, {**primary, "unknown": "x"},
                       {**primary, "continue": {"A": 1, "B": None}},
                       {**primary, "choice": "left"}, {**primary, "reason": ""}):
            with self.subTest(ballot=ballot), self.assertRaises(ValueError):
                self.score(primary, ballot)
        for field, bad in (("minutes", -1), ("minutes", True), ("usable", 1), ("dimensions", {}),
                           ("score", 0), ("score", 6), ("score", True), ("score", 2.1),
                           ("quote", "另一个故事。"), ("quote", " "), ("quote", "。"),
                           ("reason", "reasoning_content")):
            ballot = self.editor("e", 4, 0)
            entry = ballot["A"]
            target = entry if field in entry else entry["dimensions"]["pace"]
            target[field] = bad
            with self.subTest(field=field, bad=bad), self.assertRaises(ValueError):
                self.score(ballot)


if __name__ == "__main__":
    unittest.main()
