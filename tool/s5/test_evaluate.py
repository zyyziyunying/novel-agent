"""End-to-end runs use the production Genkit path and only local responses."""
from contextlib import closing, nullcontext
from copy import deepcopy
import fcntl
import json
import os
from pathlib import Path
import sqlite3
import tempfile
import unittest
from unittest.mock import patch

import evaluate
from ledger import Ledger
import runner
from runner import digest, read, write


class IntegrationTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # One real CLI adapter process for all tests. No provider credentials.
        bridge = runner.Adapter()
        adapter = bridge.__enter__()
        cls.addClassCleanup(bridge.__exit__)
        cls.adapter = adapter
        cls.enterClassContext(patch.object(runner, "Adapter", return_value=nullcontext(adapter)))

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        self.root = self.home / "evaluations"
        self.run = self.root / "test"

    def cmd(self, *args):
        return evaluate.execute(evaluate.parse(args), self.root)

    def manifest(self):
        return read(self.run / "manifest.json")

    def book(self):
        m = self.manifest()
        return closing(Ledger(self.run / "ledger.sqlite", digest(m), m["limits"], create=False))

    def test_default_plan_and_fixed_responses(self):
        plan = self.cmd()
        self.assertFalse(self.root.exists())
        self.assertEqual(len(plan["tasks"]), 16)
        self.assertNotIn("holdout", plan["splits"])
        self.assertEqual(plan["tasks"], self.cmd("plan")["tasks"])
        self.assertNotEqual(plan["tasks"], self.cmd("plan", "--seed", "4")["tasks"])
        with patch("sys.stderr"), self.assertRaises(SystemExit):
            evaluate.parse(["run", "live", "--live"])

    def test_faults_replay_and_synthetic_author_db(self):
        author = self.home / "author"
        store = author / "store-v3"
        store.mkdir(parents=True)
        db = store / "library.sqlite"
        with closing(sqlite3.connect(db)) as conn:
            conn.execute("CREATE TABLE works(id TEXT, body TEXT)")
            conn.execute("CREATE TABLE receipts(work TEXT, attempt TEXT)")
            conn.execute("INSERT INTO works VALUES ('a','S5_WORK_CANARY')")
            conn.execute("INSERT INTO receipts VALUES ('a','S5_HISTORY_CANARY')")
            conn.commit()
        before = db.read_bytes()
        data = runner.load()
        # Inject privileged metadata after the corpus gate to probe the wire.
        for case in data[0].values():
            case["answer"]["later"].append("S5_ANSWER_CANARY")
            case["origin"] = "S5_IDENTITY_CANARY"
        data[3]["cases"] = digest(list(data[0].values()))
        with patch.dict(os.environ, {"NOVEL_DATA_DIR": str(author)}), patch.object(runner, "load", return_value=data):
            paused = self.cmd("run", "test", "--faults", "--pause-after", "3")
            self.assertEqual(paused["budget"]["requests"], 3)
            with self.book() as ledger:
                prev = ledger.rows()
            with self.assertRaises(ValueError):
                self.cmd("report", "test")
            result = self.cmd("resume", "test")
            with self.book() as ledger:
                rows = ledger.rows()
                self.assertEqual(rows[:3], prev)
            self.assertEqual(result["planned"], 16)
            self.assertEqual(result["firstGenerated"], 11)
            self.assertEqual(result["generated"], 12)
            self.assertEqual(result["outcomes"], {"truncated": 3, "failed": 2, "blocked": 1,
                                                   "timeout": 2, "success": 12})
            self.assertEqual(result["pairRate"], 5/8)
            self.assertEqual(result["budget"]["requests"], 20)
            self.assertEqual(result["budget"]["heldMicroCny"], 3 * 67536)
            self.assertEqual(result["knownMicroCny"], 17 * 6096)
            self.assertIsNone(result["completionRate"])
            self.assertEqual(result["ballots"], 0)
            with self.assertRaisesRegex(ValueError, "封存"):
                self.cmd("resume", "test")
            self.assertEqual(self.cmd("report", "test"), result)
        self.assertEqual(db.read_bytes(), before)
        self.assertEqual(list(store.iterdir()), [db])
        for path in self.run.rglob("*"):
            if path.is_file():
                self.assertNotIn(b"_CANARY", path.read_bytes(), path.name)
                self.assertNotIn(b"reasoning_content", path.read_bytes(), path.name)
        for path in (self.run / "blind").iterdir():
            raw = path.read_text()
            for marker in ["deepseek", "left", "right", "answer", "secret", "salt",
                           *data[0].keys(), self.manifest()["blindSeed"]]:
                self.assertNotIn(marker, raw)
        by_task = {t["id"]: t for t in self.manifest()["tasks"]}
        wire = {}
        for row in rows:
            task = by_task[row["task"]]
            ref = row["result"]["messagesRef"]
            self.assertEqual(wire.setdefault(task["pair"], ref), ref)
            messages = json.dumps(runner.get(self.run, ref), ensure_ascii=False)
            self.assertNotIn("deepseek", messages)
            self.assertNotIn("fixture-", messages)
            self.assertNotIn(task["case"], messages)
            self.assertNotIn(data[0][task["case"]]["review"]["questions"][0], messages)

    def test_review_import_and_offline_provenance(self):
        result = self.cmd("run", "test", "--split", "dev")
        self.assertEqual(result["generated"], 4)
        original = (self.run / "report.json").read_bytes()
        self.assertIn("六维评分未测", (self.run / "report.md").read_text())
        with patch.object(runner, "Adapter", side_effect=AssertionError("复算不得启动 SDK")):
            self.cmd("report", "test")
            self.assertEqual(original, (self.run / "report.json").read_bytes())
            ballots = []
            for n in (1, 2):
                packet = read(self.run / "blind" / f"round{n}.json")
                for form in packet["templates"]:
                    if form["role"] == "reader":
                        form.update(judge="r1", choice="tie", reason="两版都能读下去。")
                        ballots.append(form)
            checks = read(self.run / "checks-template.json")
            for form in checks:
                form.update(prose=True, viewpoint=True, intent=True, reason="测试手工核对。",
                            must=[True]*len(form["must"]), forbid=[False]*len(form["forbid"]),
                            due=[True]*len(form["due"]))
            write(self.run / "ballots.json", ballots[::-1] + ballots)
            write(self.run / "checks.json", checks + checks)
            scored = self.cmd("report", "test")
            self.assertIn("有效读者 1 / 1 人", (self.run / "report.md").read_text())
            self.assertEqual(scored["ballots"], 4)
            self.assertEqual(scored["completionRate"], 1)
            self.assertEqual(scored["fulfillmentRate"], 1)
            report = read(self.run / "report.json")
            self.assertEqual(report["story"]["tide"]["review"]["readers"]["tie"], 2)
            self.assertEqual(report["role"]["edit"]["review"]["swaps"]["compared"], 1)
            write(self.run / "ballots.json", ballots)
            write(self.run / "checks.json", checks[::-1])
            self.assertEqual(scored, self.cmd("report", "test"))
            checks[0]["manifest"] = "another"
            write(self.run / "checks.json", checks)
            with self.assertRaisesRegex(ValueError, "复核表"):
                self.cmd("report", "test")
            self.assertEqual(result, self.cmd("report", "test", "--evidence", result["evidence"]))
            self.assertEqual(original, (self.run / "report.json").read_bytes())

    def test_exhaustion_prevents_dispatch(self):
        with patch.object(self.adapter, "call", wraps=self.adapter.call) as calls:
            stopped = self.cmd("run", "test", "--max-micro-cny", "67535")
            self.assertEqual(stopped["stop"], "费用余额不足")
            self.assertEqual(stopped["unstarted"], stopped["planned"])
            self.assertEqual(stopped["budget"]["requests"], 0)
            self.assertTrue(all(r.args[0].get("op") == "describe" for r in calls.call_args_list))
        self.assertEqual(stopped, self.cmd("report", "test"))

    def test_abrupt_stop_keeps_reservation_and_verifies_before_resume(self):
        self.cmd("run", "test", "--split", "dev", "--pause-after", "1")
        m = self.manifest()
        with self.book() as ledger:
            task = m["tasks"][1]
            ledger.reserve(task["id"], *runner.allocation(m["config"], task["role"]))
            runner.checkpoint(self.run, ledger)
            first = ledger.rows()
        with patch.object(self.adapter, "call", return_value={}), self.assertRaises(ValueError):
            self.cmd("resume", "test")
        with self.book() as ledger:
            self.assertEqual(ledger.rows(), first)
        with (self.run / ".s5-run").open("rb") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            with self.assertRaises(BlockingIOError):
                self.cmd("resume", "test")
        now = self.cmd("resume", "test")
        self.assertEqual(now["budget"]["requests"], 5)
        self.assertEqual(now["budget"]["heldOutputTokens"], 8192)
        with self.book() as ledger:
            rows = ledger.rows()
            self.assertEqual(first[0], rows[0])
            self.assertEqual(rows[1]["status"], "interrupted")
            self.assertEqual(rows[2]["attempt"], 2)

    def test_lost_attempt_before_resume(self):
        self.cmd("run", "test", "--pause-after", "1")
        with closing(sqlite3.connect(self.run / "ledger.sqlite")) as conn:
            conn.execute("DELETE FROM attempts")
            conn.commit()
        with patch.object(runner, "Adapter", side_effect=AssertionError()), self.assertRaisesRegex(ValueError, "摘要"):
            self.cmd("resume", "test")

    def test_missing_mixed_or_reused_artifacts_rejected(self):
        self.cmd("run", "test", "--split", "dev")
        manifest = self.manifest()
        with self.book() as ledger:
            rows = ledger.rows()
        data = runner.load()
        for field in ("code", "cases", "rubric", "drafts"):
            other = deepcopy(data)
            other[3][field] = "changed"
            with self.assertRaises(ValueError):
                runner.verify(self.run, manifest, other, rows)
        for change in ("scope", "outputRef", "messagesRef", "cost"):
            other = deepcopy(rows)
            r = other[0]
            if change == "cost":
                r["result"]["usage"]["outputTokens"] = r["output"] = 0
                r["cost"] = 2000
            else:
                r["result"][change] = other[2 if change == "messagesRef" else 1]["result"][change]
            # Even if a new checkpoint was made, semantic replay must reject the mix.
            write(self.run / "checkpoint.json", runner._checkpoint(other))
            with self.assertRaises(ValueError):
                runner.verify(self.run, manifest, data, other)
        write(self.run / "checkpoint.json", runner._checkpoint(rows))
        output = self.run / "objects" / (rows[0]["result"]["outputRef"] + ".json")
        output.rename(output.with_suffix(".missing"))
        with self.assertRaises(FileNotFoundError):
            self.cmd("report", "test")
