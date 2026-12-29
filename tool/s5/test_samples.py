"""Regression checks for the frozen Chinese samples and their three projections."""

from copy import deepcopy
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import samples
from scoring import han_count, manuscript


class SampleTests(unittest.TestCase):
    def setUp(self):
        self.cases, self.rubric = samples.load_samples()
        self.index = {case["id"]: case for case in self.cases}

    def test_story_level_split(self):
        self.assertEqual(len(self.index), 10)
        for story, split, genre in [
            ("ferry", "public", "悬疑"), ("tide", "dev", "幻想"),
            ("photo", "calibration", "现实情感"), ("clock", "holdout", "悬疑"),
        ]:
            group = [c for c in self.cases if c["story"] == story]
            self.assertEqual({(c["split"], c["genre"]) for c in group}, {(split, genre)})
            if split != "public":
                self.assertEqual({c["role"] for c in group}, {"edit", "write"})
        self.assertIn("演练", self.index["clock"]["origin"])
        self.assertIn("公开", self.index["ferry"]["origin"])
        self.assertIn("留出演练", self.rubric["protocol"]["freeze"])

    def test_ferry_preserves_public_s8_and_separates_testimony_times(self):
        path = Path(__file__).parents[1] / "s8" / "case.json"
        source = json.loads(path.read_text(encoding="utf-8"))
        public = self.index["ferry"]
        prompt, answer = public["prompt"], public["answer"]
        self.assertEqual(public["title"], source["title"])
        self.assertIn(source["chapters"][0], prompt["context"])
        self.assertIn(source["edits"]["sealed"], prompt["context"])
        self.assertEqual((prompt["minHan"], prompt["maxHan"]), (600, 800))
        live = source["expected"]["live"]
        self.assertIn(live["requiredDocument"], prompt["required"][0])
        self.assertIn(live["irrelevantDocument"], prompt["optional"][0])
        for key in ("ferry", "ferry-late", "ferry-return"):
            visible = str(self.index[key]["prompt"])
            for text in [source["edits"]["witness"], *live["forbidden"]]:
                self.assertNotIn(text, visible)
        self.assertIn(source["edits"]["witness"], self.index["ferry-early"]["prompt"]["context"])
        self.assertIn("三下", "".join(answer["must"]))
        self.assertNotIn("三下", "".join(answer["memory"]))
        self.assertIn("他早已读完信中署名", answer["probes"][0]["bad"])
        self.assertIn("猜", answer["probes"][0]["good"])
        self.assertTrue(answer["later"])
        self.assertFalse(answer["due"])
        self.assertTrue(self.index["ferry-return"]["answer"]["due"])

    def test_two_complete_responses_per_task(self):
        drafts = samples.load_drafts(self.cases)
        for case in self.cases:
            prompt, key = case["prompt"], case["answer"]
            for draft in drafts[case["id"]]:
                body = manuscript(prompt, draft)
                self.assertLessEqual(prompt["minHan"], han_count(body))
                self.assertLessEqual(han_count(body), prompt["maxHan"])
                if case["role"] == "edit":
                    before, after = key["preserve"]
                    self.assertEqual(prompt["original"], before + key["selected"] + after)
                    self.assertEqual(body, before + draft + after)
                    self.assertNotIn(key["selected"], body)
                else:
                    self.assertEqual(body, draft)

    def test_positions_are_code_points(self):
        edited = self.index["tide-edit"]
        prompt = edited["prompt"]
        original = prompt["original"]
        # One non-BMP character replaces exactly one Python code point.
        prompt["original"] = "𠮷" + original[1:]
        edited["answer"]["preserve"][0] = prompt["original"][:prompt["start"]]
        review = edited["review"]
        review["background"] = review["background"].replace(original, prompt["original"])
        samples.validate(self.cases, self.rubric)
        prompt["start"] += 1
        with self.assertRaises(ValueError):
            samples.validate(self.cases, self.rubric)

    def test_reject_overlaps_and_hidden_fields(self):
        case = self.index["tide"]
        for place, name in [
            ("prompt", "answer"), ("prompt", "future"), ("review", "model"),
            ("review", "group"), ("review", "identity"), ("review", "reasoning"),
        ]:
            with self.subTest(place=place, name=name), patch.dict(case[place], {name: "标记"}):
                with self.assertRaises(ValueError):
                    samples.validate(self.cases, self.rubric)
        for marker in [
            "S5_REASONING_CANARY", "第9章　新的情节", "模型名", "holdout", "clock-edit",
            self.index["photo"]["answer"]["probes"][0]["good"],
            self.index["ferry-late"]["answer"]["later"][0],
        ]:
            for section, field in [("prompt", "instruction"), ("review", "background")]:
                target = case[section]
                with self.subTest(marker=marker, section=section):
                    with patch.dict(target, {field: target[field] + marker}):
                        with self.assertRaises(ValueError):
                            samples.validate(self.cases, self.rubric)

    def test_conflicting_story_or_renamed_copy(self):
        for change in [
            {"split": "holdout"},
            {"id": "tide-copy", "story": "renamed", "title": "另一本书", "split": "holdout"},
            {"id": "photo"}, {"chapter": True}, {"origin": " "},
        ]:
            copied = deepcopy(self.cases)
            next(c for c in copied if c["id"] == "tide").update(change)
            with self.subTest(change=change), self.assertRaises(ValueError):
                samples.validate(copied, self.rubric)

    def test_invalid_evidence_and_incomplete_rubric(self):
        case = self.index["ferry"]
        prompt, key = case["prompt"], case["answer"]
        for target, field, value in [
            (key, "anchors", ["凭空捏造的引文"]),
            (prompt, "context", prompt["context"] + key["anchors"][0]),
            (prompt, "context", prompt["context"].replace("第1章", "第3章")),
            (key["probes"][0], "good", key["probes"][0]["bad"]),
            (key, "due", key["later"]),
            (key, "must", []), (prompt, "maxHan", 0), (prompt, "minHan", True),
            (self.rubric["dimensions"]["emotion"], "5", ""),
            (self.rubric["dimensions"]["pace"], "2", "未定义锚点"),
            (self.rubric, "protocol", {}),
        ]:
            with self.subTest(field=field), patch.dict(target, {field: value}):
                with self.assertRaises(ValueError):
                    samples.validate(self.cases, self.rubric)

    def test_no_shared_mutation_or_bad_draft(self):
        self.index["ferry"]["prompt"]["instruction"] = "已更改"
        self.assertNotEqual(self.cases, samples.load_samples()[0])
        drafts = samples.load_drafts(self.cases)
        with patch.object(samples, "_read", return_value=drafts):
            first = drafts["ferry"][0]
            for bad in [[first, first], [first, "太短"], [first], [first, "S5_IDENTITY_CANARY" + first]]:
                with patch.dict(drafts, {"ferry": bad}), self.assertRaises(ValueError):
                    samples.load_drafts(self.cases)

    def test_reject_external_alias_or_duplicate_json_keys(self):
        with TemporaryDirectory() as temp, patch.object(samples, "_ROOT", Path(temp)):
            path = Path(temp) / "corpus.json"
            source = Path(temp) / "unrelated.json"
            source.write_text("[]", encoding="utf-8")
            path.symlink_to(source)
            with self.assertRaisesRegex(ValueError, "独立文件"):
                samples.load_samples()
            path.unlink()
            path.hardlink_to(source)
            with self.assertRaisesRegex(ValueError, "独立文件"):
                samples.load_samples()
            path.unlink()
            path.write_text('[{"id":"a","id":"b"}]', encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "重复字段"):
                samples.load_samples()


if __name__ == "__main__":
    unittest.main()
