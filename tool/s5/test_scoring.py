"""S5 手算样本。独立于语料、模型、账本与磁盘，逐项检查分母和证据。"""

from copy import deepcopy
import unittest

import scoring


CASES = {
    "door": {
        "chapter": 2,
        "prompt": {"minHan": 6, "maxHan": 7, "context": "第1章　门未开。"},
        "answer": {"must": ["等待"], "forbid": ["闯门"], "due": ["夜色", "守候"]},
        "review": {"background": "等待开门。", "questions": ["还想看后续吗？"]},
    },
    "letter": {
        "chapter": 2,
        "prompt": {"minHan": 6, "maxHan": 6, "context": "第1章　她不识字。",
                   "original": "𠀀笑。她看信。\n 尾", "start": 3, "end": 6},
        "answer": {"must": ["看信"], "forbid": ["自行读信"], "due": []},
        "review": {"background": "收到信。", "questions": ["动作是否可信？"]},
    },
}
TEXTS = {
    "a-ok": "𠀀在等。\n 门没开。",
    "b-ok": "天黑。门还未打开。",
    "c-ok": "她读信",
}


def task(code, case, role, group, pair):
    return {"id": code, "story": case, "case": case, "role": role, "group": group, "pair": pair}


TASKS = [
    task("a", "door", "write", "left", "door/1"),
    task("b", "door", "write", "right", "door/1"),
    task("c", "letter", "edit", "left", "letter/1"),
    task("d", "letter", "edit", "right", "letter/1"),
    task("e", "door", "write", "left", "door/2"),
    task("f", "door", "write", "right", "door/2"),
]


def attempt(code, index, status, cost, output):
    return {"id": f"{code}-{index}", "task": code, "attempt": index, "status": status,
            "cost": cost, "output": output,
            "result": {"outputRef": code + "-ok"} if status == "success" else {}}


ROWS = [
    attempt("a", 1, "success", 10, 2),
    attempt("b", 1, "truncated", 3, 1),
    attempt("b", 2, "success", 12, 3),
    attempt("c", 1, "success", 8, 2),
    attempt("d", 1, "blocked", 2, 0),
    attempt("e", 1, "timeout", None, None),
    attempt("e", 2, "failed", 2, 1),
    attempt("f", 1, "failed", None, None),
]


def check(code, due, issues, forbidden=False):
    return {"task": code, "output": code + "-ok", "prose": True, "viewpoint": True,
            "intent": True, "must": [True], "forbid": [forbidden], "due": due,
            "reason": "对照原稿逐项核验。", "issues": issues}


ISSUE = {
    "kind": "knowledge", "decision": "confirmed", "reason": "没有识字来源。",
    "prior": {"chapter": 1, "start": 4, "quote": "她不识字。"},
    "current": {"chapter": 2, "start": 3, "quote": "她读信。"},
}
CHECKS = [
    check("a", [True, True], [{
        "kind": "other", "decision": "pending", "reason": "还缺前文。",
        "prior": None, "current": {"chapter": 2, "start": 6, "quote": "门没开。"},
    }]),
    check("b", [True, False], [{
        "kind": "other", "decision": "cleared", "reason": "前后一致。",
        "prior": {"chapter": 1, "start": 4, "quote": "门未开。"},
        "current": {"chapter": 2, "start": 3, "quote": "门还未打开。"},
    }]),
    check("c", [], [ISSUE], forbidden=True),
]


def evaluate(rows=ROWS, checks=CHECKS, texts=TEXTS):
    return scoring.evaluate(TASKS, rows, CASES, texts.get, checks)


class ScoringTest(unittest.TestCase):
    def test_hand_count_and_replay(self):
        report, pairs, forms = evaluate()
        # 六个预定题次。a 首次通过，b 重试后通过，c 触犯禁项，d 被拦截，e/f 失败。
        expected = {
            "planned": 6, "attempts": 8, "retries": 2, "unstarted": 0,
            "outcomes": {"success": 3, "truncated": 1, "blocked": 1, "failed": 2, "timeout": 1},
            "firstGenerated": 2, "generated": 3, "lengthOk": 3, "reviewed": 3, "pendingChecks": 0,
            "firstConfirmed": 1, "confirmedComplete": 2,
            "firstCompletionRate": 1/6, "completionRate": 2/6,
            "eligiblePairs": 1, "plannedPairs": 3, "pairRate": 1/3,
            "reviewedHan": 19, "contradictions": 1, "per10kHan": 10000/19,
            "knowledgeLeaks": 1, "pendingIssues": 1, "due": 4, "duePlanned": 8,
            "fulfillmentRate": 3/4, "knownMicroCny": 37, "unknownCost": 2, "knownOutputTokens": 9,
        }
        for key, value in expected.items():
            with self.subTest(key=key):
                self.assertEqual(report["overall"][key], value)
        self.assertEqual(evaluate(ROWS[::-1] + ROWS, CHECKS[::-1] + CHECKS), (report, pairs, forms))
        self.assertEqual(pairs, [{"id": "door/1", "left": TEXTS["a-ok"], "right": TEXTS["b-ok"],
                                  "review": CASES["door"]["review"]}])
        self.assertEqual([form["task"] for form in forms], ["a", "b", "c"])
        self.assertEqual(forms[0]["due"], [None, None])
        self.assertEqual(forms[2]["issues"], [])
        self.assertEqual(report["story"]["door"]["completionRate"], 2/4)
        self.assertEqual(report["role"]["edit"]["completionRate"], 0)
        self.assertIsNone(report["role"]["edit"]["fulfillmentRate"])
        self.assertEqual(report["group"]["right"]["retries"], 1)
        self.assertNotIn("pairRate", report["group"]["left"])
        a, b, c = report["tasks"][:3]
        self.assertEqual([t["han"] for t in (a, b, c)], [6, 7, 6])
        self.assertEqual([t["nonSpace"] for t in (a, b, c)], [8, 9, 8])
        self.assertEqual(b["outcomes"], ["truncated", "success"])
        self.assertEqual(b["cleared"], 1)
        self.assertFalse(c["complete"])
        # 已生成但没有 usage 的稿件仍参与复核，费用与用量仅累计已知部分。
        unknown = evaluate(rows=[{**ROWS[0], "cost": None, "output": None}, *ROWS[1:]])[0]["overall"]
        self.assertEqual(unknown["completionRate"], 2/6)
        self.assertEqual((unknown["knownMicroCny"], unknown["unknownCost"], unknown["knownOutputTokens"]),
                         (27, 3, 7))

    def test_missing_checks_unknown_rates_and_no_applicable_cases(self):
        missing = evaluate(checks=[])[0]["overall"]
        self.assertEqual((missing["reviewed"], missing["pendingChecks"]), (0, 3))
        for k in ("completionRate", "firstCompletionRate", "per10kHan", "fulfillmentRate"):
            self.assertIsNone(missing[k])
        # b 只在重试后有完整稿。缺 b 的复核不会影响 a 的首次通过率。
        partial = evaluate(checks=[CHECKS[0], CHECKS[2]])[0]["overall"]
        self.assertEqual(partial["firstCompletionRate"], 1/6)
        self.assertIsNone(partial["completionRate"])
        self.assertEqual((partial["reviewedHan"], partial["due"], partial["duePlanned"]), (12, 2, 8))
        self.assertEqual(partial["fulfillmentRate"], 1)
        self.assertEqual(partial["per10kHan"], 10000/12)
        self.assertEqual(evaluate(rows=[], checks=[])[0]["overall"]["unstarted"], 6)
        empty = scoring.summarize([])
        for k in ("firstCompletionRate", "completionRate", "pairRate", "per10kHan", "fulfillmentRate"):
            self.assertIsNone(empty[k])

    def test_failing_length_is_decidable_and_preserves_the_whole_text(self):
        for text in ("太短。", TEXTS["b-ok"] + "尾"):
            report, pairs, _ = evaluate(checks=[CHECKS[0], CHECKS[2]], texts={**TEXTS, "b-ok": text})
            self.assertEqual(pairs[0]["right"], text)
            self.assertFalse(report["tasks"][1]["lengthOk"])
            self.assertIs(report["tasks"][1]["complete"], False)
            self.assertEqual(report["overall"]["completionRate"], 1/6)

    def test_unicode_count_and_exact_edit_boundaries(self):
        self.assertEqual(scoring.han_count("漢字𠀀々〇\t ABC，。！あ한🙂"), 5)
        prompt = CASES["letter"]["prompt"]
        self.assertEqual(scoring.manuscript(prompt, "她读信"), "𠀀笑。她读信。\n 尾")
        for start, end in ((-1, 1), (1, 1), (4, 3), (1, 99), (True, 3), (1.0, 3)):
            with self.subTest(start=start, end=end), self.assertRaises(ValueError):
                scoring.manuscript({**prompt, "start": start, "end": end}, "替换")
        for missing in (None, "", "\t "):
            with self.assertRaises(ValueError):
                evaluate(texts={**TEXTS, "a-ok": missing})

    def test_bad_or_incomplete_attempt_history(self):
        for rows in (
            [ROWS[2]], [ROWS[0], {**ROWS[0], "cost": None}], [attempt("other", 1, "failed", 0, 0)],
            [attempt("a", True, "success", 10, 2)], [attempt("a", 1, "invalid", 0, 0)],
            [ROWS[0], attempt("a", 2, "success", 12, 2)],
            [ROWS[4], attempt("d", 2, "failed", 0, 0)],
            [attempt("d", 1, "running", None, None), attempt("d", 2, "failed", 0, 0)],
        ):
            with self.subTest(rows=rows), self.assertRaises(ValueError):
                scoring.histories(TASKS, rows)

    def test_bad_forms_and_type_sensitive_duplicate_check(self):
        a = CHECKS[0]
        for checks in (
            [check("d", [], [])], [{**a, "output": "b-ok"}], [{**a, "reason": ""}],
            [{**a, "reason": "S5_REASONING_CANARY"}],
            [{**a, "must": []}], [{**a, "forbid": [None]}], [{**a, "due": [1, True]}],
            [a, {**a, "reason": "另一意见"}], [a, {**a, "must": [1]}],
        ):
            with self.subTest(checks=checks), self.assertRaises(ValueError):
                evaluate(checks=checks)

    def test_each_requirement_affects_completion_but_not_the_vote_pool(self):
        for key, bad in (("prose", False), ("viewpoint", False), ("intent", False),
                         ("must", [False]), ("forbid", [True])):
            report, pairs, _ = evaluate(checks=[{**CHECKS[0], key: bad}, *CHECKS[1:]])
            self.assertEqual(report["overall"]["completionRate"], 1/6)
            self.assertEqual(len(pairs), 1)

    def test_issue_needs_verifiable_chapters_locations_and_decision(self):
        for side, update in (
            ("prior", {"chapter": 2}), ("prior", {"quote": "她识字。"}),
            ("current", {"chapter": 1}), ("current", {"start": 4}),
            ("current", {"start": -1}), ("current", {"quote": ""}),
        ):
            issue = deepcopy(ISSUE)
            issue[side].update(update)
            with self.subTest(side=side, update=update), self.assertRaises(ValueError):
                evaluate(checks=[check("c", [], [issue])])
        for issues in ([ISSUE, ISSUE], [{**ISSUE, "prior": None}], [{**ISSUE, "current": None}],
                       [{**ISSUE, "reason": ""}], [{**ISSUE, "decision": "guessed"}],
                       [{**ISSUE, "reason": "S5_CREDENTIAL_CANARY"}]):
            with self.subTest(issues=issues), self.assertRaises(ValueError):
                evaluate(checks=[check("c", [], issues)])

    def test_prior_chapter_must_match_the_cited_line(self):
        cases = deepcopy(CASES)
        cases["letter"]["chapter"] = 3
        cases["letter"]["prompt"]["context"] = "第1章　夜深。\n第2章　她不识字。"
        issue = deepcopy(ISSUE)
        issue["prior"].update(chapter=2, start=12)
        issue["current"]["chapter"] = 3
        checks = [check("c", [], [issue])]
        report, _, _ = scoring.evaluate(TASKS, ROWS, cases, TEXTS.get, checks)
        self.assertEqual(report["overall"]["knowledgeLeaks"], 1)
        # 章号 1 也早于本章，但不能与第 2 章的位置和原句混用。
        issue["prior"]["chapter"] = 1
        with self.assertRaises(ValueError):
            scoring.evaluate(TASKS, ROWS, cases, TEXTS.get, checks)


if __name__ == "__main__":
    unittest.main()
