import os
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from threading import Barrier
from unittest.mock import patch

from ledger import BudgetError, Ledger, safe_run


def limits(**edits):
    return {
        "maxRequests": 3,
        "maxOutputTokens": 300,
        "maxMicroCny": 3000,
        "deadline": 4_102_444_800,
        "maxRetries": 1,
        "models": ["fixture"],
        "allowUnpriced": False,
        **edits,
    }


class S5Test(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name).resolve()
        self.root = self.home / "evaluations"
        self.run = safe_run(self.root, "case", create=True)
        self.path = self.run / "ledger.sqlite"

    def open(self, cap=None, **options):
        ledger = Ledger(self.path, "frozen", limits() if cap is None else cap, **options)
        self.addCleanup(ledger.close)
        return ledger


class BudgetTest(S5Test):
    def test_two_writers_only_one_dispatch(self):
        cap = limits(maxRequests=1)
        observer = self.open(cap)
        ready = Barrier(2)
        sent = []

        def dispatch(task):
            book = Ledger(self.path, "frozen", cap, create=False)
            try:
                ready.wait(timeout=5)
                try:
                    token = book.reserve(task, "fixture", 100, 1000)
                except BudgetError as exc:
                    self.assertIn("请求额度", str(exc))
                    return
                sent.append(token)
                book.finish(token, "success", {"text": "演示"}, output=20, cost=40)
            finally:
                book.close()

        with ThreadPoolExecutor(max_workers=2) as pool:
            list(pool.map(dispatch, ("selection", "judge")))
        self.assertEqual(sent, ["1"])
        self.assertEqual(observer.totals()["requests"], 1)
        self.assertEqual(observer.totals()["microCny"], 40)
        self.assertEqual(observer.rows()[0]["result"], {"text": "演示"})

    def test_processes_share_the_same_reservation(self):
        cap = limits(maxMicroCny=1000)
        book = self.open(cap)
        script = f"""
import sys
from pathlib import Path
from ledger import BudgetError, Ledger
book = Ledger(Path(sys.argv[1]), "frozen", {cap!r}, create=False)
try:
    book.reserve(sys.argv[2], "fixture", 1, 1000)
except BudgetError as exc:
    if "费用" not in str(exc):
        raise
    print("paused")
else:
    print("sent")
finally:
    book.close()
"""
        with ThreadPoolExecutor(max_workers=2) as workers:
            jobs = [workers.submit(
                subprocess.run,
                [sys.executable, "-B", "-c", script, str(self.path), task],
                text=True, capture_output=True, check=True,
                cwd=Path(__file__).parent, env={"PATH": os.defpath}, timeout=10,
            ) for task in ("write", "audit")]
            self.assertCountEqual([job.result().stdout.strip() for job in jobs],
                                  ["paused", "sent"])
        self.assertEqual(book.totals()["inFlight"], 1)
        self.assertEqual(book.totals()["heldMicroCny"], 1000)

    def test_inflight_and_balance(self):
        book = self.open()
        a = book.reserve("write", "fixture", 290, 2900)
        self.assertEqual(book.totals()["inFlight"], 1)
        with self.assertRaisesRegex(BudgetError, "输出"):
            book.reserve("style", "fixture", 11, 5)
        with self.assertRaisesRegex(BudgetError, "费用"):
            book.reserve("memory", "fixture", 5, 101)
        with self.assertRaises(BudgetError):
            book.reserve("write", "fixture", 1, 1, retry=True)
        book.finish(a, "truncated", {}, output=220, cost=1200)
        b = book.reserve("style", "fixture", 80, 1800)
        book.finish(b, "failed", {}, output=10)
        used = book.totals()
        self.assertEqual(used["outputTokens"], 230)
        self.assertEqual(used["heldOutputTokens"], 0)
        self.assertEqual(used["heldMicroCny"], 1800)
        self.assertEqual(used["microCny"], 3000)
        with self.assertRaisesRegex(BudgetError, "费用"):
            book.reserve("judge", "fixture", 1, 1)

    def test_restart_after_abrupt_exit_keeps_prior_reservations(self):
        book = self.open()
        done = book.reserve("plan", "fixture", 100, 1000)
        book.finish(done, "success", {"text": "落库成功"}, output=80, cost=600)
        book.close()
        # Simulate a crash after reservation but before writing any response.
        script = (
            "import os, sys; from pathlib import Path; from ledger import Ledger;"
            f"b=Ledger(Path(sys.argv[1]),'frozen',{limits()!r},create=False);"
            "b.reserve('memory','fixture',100,1000); os._exit(39)"
        )
        proc = subprocess.run(
            [sys.executable, "-B", "-c", script, str(self.path)],
            cwd=Path(__file__).parent, env={"PATH": os.defpath}, timeout=10,
        )
        self.assertEqual(proc.returncode, 39)
        restored = self.open(create=False)
        self.assertEqual(restored.totals()["inFlight"], 1)
        self.assertEqual(restored.interrupt(), 1)
        self.assertEqual(restored.interrupt(), 0)
        with self.assertRaises(BudgetError):
            restored.reserve("plan", "fixture", 100, 1000, retry=True)
        with self.assertRaises(BudgetError):
            restored.reserve("memory", "fixture", 100, 1000)
        with self.assertRaisesRegex(BudgetError, "更换"):
            restored.reserve("memory", "fixture", 90, 1000, retry=True)
        b = restored.reserve("memory", "fixture", 100, 1000, retry=True)
        restored.finish(b, "timeout", {})
        self.assertEqual([r["status"] for r in restored.rows()],
                         ["success", "interrupted", "timeout"])
        self.assertEqual([r["attempt"] for r in restored.rows()], [1, 1, 2])
        self.assertEqual(restored.totals(), {
            "requests": 3, "microCny": 2600, "heldMicroCny": 2000,
            "outputTokens": 280, "heldOutputTokens": 200, "inFlight": 0,
            "unpriced": 0, "overruns": 0,
        })
        with self.assertRaisesRegex(BudgetError, "重试"):
            restored.reserve("memory", "fixture", 100, 1000, retry=True)

    def test_preflight_whitelist_deadline_and_unpriced(self):
        cap = limits()
        book = self.open(cap)
        cap["models"].append("changed")
        for model, tokens, quote in (("changed", 10, 1), ("fixture", -1, 1),
                                     ("fixture", 10, None), ("fixture", 10, -1),
                                     ("fixture", True, 0), ("fixture", 1, 2.5)):
            with self.assertRaises(BudgetError):
                book.reserve("chapter", model, tokens, quote)
        with patch("ledger.time.time", return_value=cap["deadline"]):
            with self.assertRaisesRegex(BudgetError, "截止"):
                book.reserve("chapter", "fixture", 10, 1)
        self.assertEqual(book.rows(), [])
        extra = safe_run(self.root, "unpriced", create=True) / "ledger.sqlite"
        with self.assertRaises(BudgetError):
            Ledger(extra, "other", limits(maxMicroCny=None))
        self.assertFalse(extra.exists())
        unpriced = Ledger(extra, "other", limits(maxMicroCny=None, allowUnpriced=True))
        self.addCleanup(unpriced.close)
        attempt = unpriced.reserve("chapter", "fixture", 10, None)
        unpriced.finish(attempt, "timeout", {})
        self.assertIsNone(unpriced.totals()["microCny"])
        self.assertEqual(unpriced.totals()["heldOutputTokens"], 10)

    def test_missing_ledger_version_mismatch_and_immutable_receipt(self):
        for arg in ({"create": False}, {"readonly": True}):
            with self.assertRaises(BudgetError):
                self.open(**arg)
        self.assertFalse(self.path.exists())
        book = self.open()
        attempt = book.reserve("draft", "fixture", 8, 12)
        for key in ("reasoning_content", "reasoningContent", "Api_Key", "Authorization"):
            with self.assertRaises(BudgetError):
                book.finish(attempt, "failed", {"usage": [{key: "HIDDEN-MARKER"}]})
        book.finish(attempt, "failed", {"code": "bad"}, output=2, cost=3)
        book.finish(attempt, "failed", {"code": "bad"}, output=2, cost=3)
        with self.assertRaises(BudgetError):
            book.finish(attempt, "success", {}, output=2, cost=3)
        book.close()
        original = self.path.read_bytes()
        self.assertNotIn(b"HIDDEN-MARKER", original)
        with self.assertRaises(BudgetError):
            Ledger(self.path, "different", limits())
        with self.assertRaises(BudgetError):
            self.open(limits(maxRequests=30))
        check = self.open(readonly=True)
        with self.assertRaises(BudgetError):
            check.interrupt()
        with self.assertRaises(BudgetError):
            check.reserve("other", "fixture", 10, 10)
        self.assertEqual(check.totals()["requests"], 1)
        self.assertEqual(self.path.read_bytes(), original)

    def test_overrun_is_recorded_and_prevents_any_more_calls(self):
        book = self.open()
        first = book.reserve("write", "fixture", 9, 20)
        second = book.reserve("selection", "fixture", 8, 18)
        book.finish(first, "success", {"text": "无截断"}, output=9, cost=21)
        with self.assertRaisesRegex(BudgetError, "暂停"):
            book.reserve("style", "fixture", 10, 10)
        book.finish(second, "success", {}, output=4, cost=15)
        self.assertEqual(book.totals()["microCny"], 36)
        self.assertEqual(book.totals()["overruns"], 1)


class IsolationTest(S5Test):
    def test_reserved_names_leave_root_usable(self):
        for name in ("store-v3", "STORE-V3", "Agent.lock", "library.sqlite", "workspace.json"):
            with self.assertRaises(ValueError):
                safe_run(self.root, name, create=True)
            self.assertFalse((self.root / name).exists())
        safe_run(self.root, "another", create=True)
        self.assertEqual(safe_run(self.root, "case", create=False), self.run)

    def test_synthetic_author_directory_and_aliases_unchanged(self):
        author = self.home / "author"
        store = author / "store-v3"
        store.mkdir(parents=True)
        db = store / "library.sqlite"
        with sqlite3.connect(db) as conn:
            conn.execute("CREATE TABLE history(id TEXT PRIMARY KEY, receipt TEXT)")
            conn.execute("INSERT INTO history VALUES('work-a','old receipt')")
        conn.close()
        before = db.read_bytes()
        alias = self.home / "alias"
        alias.symlink_to(author, target_is_directory=True)
        for path in (author, store, alias, alias / "child"):
            with self.assertRaises(ValueError):
                safe_run(path, "unsafe", create=True, author=author)
        with self.assertRaises(ValueError):
            safe_run(author / "nested", "run", create=True)
        with patch.dict(os.environ, {"NOVEL_DATA_DIR": str(alias)}):
            with self.assertRaises(ValueError):
                safe_run(author, "run", create=True)
        with self.assertRaises(ValueError):
            safe_run(self.root, "case", create=False, author=self.run)
        with self.assertRaises(ValueError):
            safe_run(self.root, "new", create=True, author=self.root / "NEW")
        self.path.hardlink_to(db)
        with self.assertRaises(ValueError):
            self.open()
        self.path.unlink()
        journal = self.run / "ledger.sqlite-journal"
        journal.hardlink_to(db)
        with self.assertRaises(ValueError):
            self.open()
        self.assertFalse(self.path.exists())
        self.assertEqual(list(author.iterdir()), [store])
        self.assertEqual(db.read_bytes(), before)
        with sqlite3.connect(db.as_uri() + "?mode=ro", uri=True) as verify:
            self.assertEqual(verify.execute("SELECT * FROM history").fetchall(),
                             [("work-a", "old receipt")])
        verify.close()

    def test_reject_run_reuse_escapes_and_tampering(self):
        self.assertEqual(safe_run(self.root, "case", create=False), self.run)
        for name in ("", "../case", "a/b", "/abs", ".", "..", "case"):
            with self.assertRaises(ValueError):
                safe_run(self.root, name, create=True)
        with self.assertRaises(ValueError):
            safe_run(self.run, "nested", create=True)
        nested = self.run / "private"
        nested.mkdir()
        (nested / "output").symlink_to(self.home / "other")
        with self.assertRaises(ValueError):
            safe_run(self.root, "case", create=False)
        renamed = self.root / "renamed"
        self.run.rename(renamed)
        with self.assertRaises(ValueError):
            safe_run(self.root, renamed.name, create=False)

    def test_require_original_run_marker_and_avoid_both_default_libraries(self):
        marker = self.run / ".s5-run"
        replacement = self.home / "marker"
        marker.rename(replacement)
        with self.assertRaises(ValueError):
            safe_run(self.root, "case", create=False)
        marker.symlink_to(replacement)
        with self.assertRaises(ValueError):
            safe_run(self.root, "case", create=False)
        # Stand in for both application entrypoints without ever opening a real library.
        with patch("ledger.__file__", str(self.home / "tool/s5/ledger.py")):
            for name in ("workbench-web-data", "novel-data"):
                author = self.home / ".local" / name
                with self.assertRaises(ValueError):
                    safe_run(author, "new", create=True)
                self.assertFalse(author.exists())
