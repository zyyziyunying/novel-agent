"""Isolated S5 runs and an atomic, per-manifest dispatch budget."""

from __future__ import annotations

import json
import os
import re
import sqlite3
import stat
import threading
import time
import unicodedata
from contextlib import contextmanager
from pathlib import Path


class BudgetError(ValueError):
    """The caller must not send a request if a reservation fails."""


_MARKER = ".s5-run"
_WORKSPACE = {"agent.lock", "store-v3", "library.sqlite", "workspace.json",
              "library-workspace.json", "format2.backup"}


def _directory(path: Path) -> Path:
    if ".." in path.parts:
        raise ValueError("评测路径不能回溯父目录")
    path = path.absolute()
    # macOS exposes its private temporary directories under /var and /tmp.
    # Admit only those two system aliases with their exact canonical targets.
    if len(path.parts) > 1 and path.parts[1] in {"tmp", "var"}:
        system = Path("/", path.parts[1])
        canonical = Path("/private", path.parts[1])
        if system.is_symlink() and system.resolve() == canonical:
            path = canonical / path.relative_to(system)
    for component in [*reversed(path.parents), path]:
        if component.is_symlink():
            raise ValueError("评测目录及其祖先不能是符号链接")
    return path


def _normalized(path: Path) -> Path:
    # Also reject prospective aliases on case-insensitive, normalizing volumes.
    return Path(unicodedata.normalize("NFC", str(path.resolve())).casefold())


def _isolated_files(directory: Path) -> None:
    for item in directory.iterdir():
        try:
            info = item.lstat()
        except FileNotFoundError:
            # A second connection may have just committed its transaction.
            if item.name == "ledger.sqlite-journal":
                continue
            raise
        if item.name in _WORKSPACE:
            raise ValueError("评测目录含作者库标志")
        if stat.S_ISDIR(info.st_mode):
            _isolated_files(item)
        elif not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise ValueError("评测文件不能是链接或特殊文件")


def safe_run(root: Path, run_id: str, *, create: bool, author: Path | None = None) -> Path:
    """Only the caller-owned evaluation root may contain a fresh marked run."""
    if not isinstance(run_id, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,127}", run_id):
        raise ValueError("运行编号仅允许字母、数字、点、下划线和连字符")
    if run_id.casefold() in _WORKSPACE:
        raise ValueError("运行编号不能与工作区标志同名")
    root = _directory(root)
    run = _directory(root / run_id)
    local = Path(__file__).resolve().parents[2] / ".local"
    protected = [local / "workbench-web-data", local / "novel-data"]
    if author is not None:
        protected.append(author)
    if os.getenv("NOVEL_DATA_DIR"):
        protected.append(Path(os.environ["NOVEL_DATA_DIR"]))
    target = _normalized(run)
    for original in protected:
        other = _normalized(original)
        if target.is_relative_to(other) or other.is_relative_to(target):
            raise ValueError("评测目录与作者工作区重叠")
    for parent in [*reversed(run.parents), run]:
        if any(os.path.lexists(parent / name) for name in _WORKSPACE):
            raise ValueError("禁止在作者工作区内评测")
        if parent != run and os.path.lexists(parent / _MARKER):
            raise ValueError("评测运行不能嵌套")
    marker = run / _MARKER
    signature = f"novel-agent-lab/s5/1/{run_id}\n".encode()
    if create:
        root.mkdir(parents=True, exist_ok=True, mode=0o700)
        if os.path.lexists(run):
            raise ValueError("运行编号已存在，拒绝覆盖")
        run.mkdir(mode=0o700)
        with marker.open("xb") as stream:
            stream.write(signature)
            stream.flush()
            os.fsync(stream.fileno())
    else:
        if not os.path.lexists(marker):
            raise ValueError("缺少评测目录标记")
        info = marker.lstat()
        if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1
                or info.st_size != len(signature) or marker.read_bytes() != signature):
            raise ValueError("评测标记或运行编号不匹配")
        _isolated_files(run)
    return run


def _integer(value, lower=0) -> int:
    if type(value) is not int or not lower <= value <= 2**53 - 1:
        raise BudgetError("限额和用量必须为范围内的整数")
    return value


def _json(value: dict) -> str:
    return json.dumps(value, sort_keys=True, ensure_ascii=False, allow_nan=False,
                      separators=(",", ":"))


def _check_limits(limits: dict) -> None:
    if not isinstance(limits, dict) or set(limits) != {
        "maxRequests", "maxOutputTokens", "maxMicroCny", "maxRetries",
        "deadline", "models", "allowUnpriced",
    }:
        raise BudgetError("预算字段缺失或未知")
    for key in ("maxRequests", "maxOutputTokens", "maxRetries", "deadline"):
        _integer(limits[key])
    models = limits["models"]
    if (not isinstance(models, list) or not models
            or not all(isinstance(m, str) and m.strip() for m in models)
            or len(set(models)) != len(models)):
        raise BudgetError("需要明确的模型白名单")
    if type(limits["allowUnpriced"]) is not bool:
        raise BudgetError("必须明确是否允许无报价")
    if limits["maxMicroCny"] is not None:
        _integer(limits["maxMicroCny"])
    elif not limits["allowUnpriced"]:
        raise BudgetError("未设置费用上限，需要单独确认仅按请求和 token 控制")


def _result_json(result: dict) -> str:
    def inspect(value):
        if isinstance(value, dict):
            for key, child in value.items():
                if not isinstance(key, str) or re.sub(r"[^a-z]", "", key.lower()) in {
                    "apikey", "authorization", "accesstoken", "sessiontoken", "password",
                    "secret", "reasoningcontent", "reasoningtext", "chainofthought",
                    "rawresponse", "headers",
                }:
                    raise BudgetError("记录含敏感字段")
                inspect(child)
        elif isinstance(value, (list, tuple)):
            for entry in value:
                inspect(entry)

    if not isinstance(result, dict):
        raise BudgetError("尝试结果需要对象")
    inspect(result)
    return _json(result)


_SCHEMA = """
CREATE TABLE attempts(
 id INTEGER PRIMARY KEY, task TEXT NOT NULL, attempt INTEGER NOT NULL,
 model TEXT NOT NULL, reservedOutput INTEGER NOT NULL, reservedMicroCny INTEGER,
 startedMs INTEGER NOT NULL, finishedMs INTEGER, status TEXT NOT NULL,
 result TEXT, output INTEGER, cost INTEGER, UNIQUE(task, attempt)
)
"""


class Ledger:
    """One SQLite transaction per reserve or settlement. No network work inside."""

    def __init__(self, path: Path, manifest_hash: str, limits: dict, *,
                 create: bool = True, readonly: bool = False):
        _check_limits(limits)
        if not isinstance(manifest_hash, str) or not manifest_hash.strip():
            raise BudgetError("缺少清单标识")
        if path.name != "ledger.sqlite":
            raise BudgetError("预算库必须是隔离目录中的 ledger.sqlite")
        folder = safe_run(path.parent.parent, path.parent.name, create=False)
        path = folder / path.name
        exists = path.exists()
        if not exists and (readonly or not create):
            raise BudgetError("恢复或复算时禁止新建缺失的账本")
        frozen = _json(limits)
        self._limits = json.loads(frozen)
        self._lock = threading.Lock()
        self._readonly = readonly
        mode = "ro" if readonly else "rw" if exists else "rwc"
        self._db = sqlite3.connect(f"{path.as_uri()}?mode={mode}", uri=True,
                                   timeout=10, isolation_level=None, check_same_thread=False)
        self._db.row_factory = sqlite3.Row
        try:
            self._db.execute("PRAGMA trusted_schema=OFF")
            if not readonly:
                self._db.execute("PRAGMA synchronous=FULL")
            with self._transaction(readonly=readonly):
                tables = {r[0] for r in self._db.execute(
                    "SELECT name FROM sqlite_master WHERE type='table'")}
                expected = (1, folder.name, manifest_hash, frozen)
                if not tables and not exists:
                    self._db.execute("CREATE TABLE config(version INTEGER PRIMARY KEY, "
                                     "run TEXT, manifest TEXT, limits TEXT)")
                    self._db.execute("INSERT INTO config VALUES(?,?,?,?)", expected)
                    self._db.execute(_SCHEMA)
                elif tables != {"config", "attempts"} or [
                    tuple(row) for row in self._db.execute("SELECT * FROM config")
                ] != [expected]:
                    raise BudgetError("运行、清单或预算版本不匹配")
        except BaseException:
            self._db.close()
            raise

    @contextmanager
    def _transaction(self, *, readonly=False):
        if self._readonly and not readonly:
            raise BudgetError("复算时账本只读")
        with self._lock:
            self._db.execute("BEGIN" if readonly else "BEGIN IMMEDIATE")
            try:
                yield
                self._db.execute("COMMIT")
            except BaseException:
                if self._db.in_transaction:
                    self._db.execute("ROLLBACK")
                raise

    def _totals(self) -> dict:
        # Missing usage never releases a reservation, even after a restart.
        counts = self._db.execute("""
            SELECT count(*) AS requests,
              coalesce(sum(status='running'),0) AS inFlight,
              coalesce(sum(coalesce(output,reservedOutput)),0) AS outputTokens,
              coalesce(sum(CASE WHEN output IS NULL THEN reservedOutput END),0) AS heldOutputTokens,
              coalesce(sum(coalesce(cost,reservedMicroCny)),0) AS microCny,
              coalesce(sum(CASE WHEN cost IS NULL THEN reservedMicroCny END),0) AS heldMicroCny,
              count(*)-count(coalesce(cost,reservedMicroCny)) AS unpriced,
              count(CASE WHEN output>reservedOutput OR cost>reservedMicroCny THEN 1 END) AS overruns
            FROM attempts
        """).fetchone()
        result = dict(counts)
        if result["unpriced"]:
            result["microCny"] = result["heldMicroCny"] = None
        return result

    def totals(self) -> dict:
        with self._lock:
            return self._totals()

    def reserve(self, task: str, model: str, output: int, cost: int | None, *,
                retry: bool = False) -> str:
        cap = self._limits
        if not isinstance(task, str) or not task.strip() or model not in cap["models"]:
            raise BudgetError("缺少任务标识或模型不在白名单")
        _integer(output, 1)
        if cost is None:
            if not cap["allowUnpriced"] or cap["maxMicroCny"] is not None:
                raise BudgetError("无报价，无法保证费用上限")
        else:
            _integer(cost)
        with self._transaction():
            last = self._db.execute(
                "SELECT * FROM attempts WHERE task=? ORDER BY attempt DESC LIMIT 1", (task,),
            ).fetchone()
            if last is None:
                if retry:
                    raise BudgetError("没有可重试的原任务")
                attempt = 1
            else:
                if last["status"] in {"success", "running", "blocked"}:
                    raise BudgetError("已完成、在途或被拦截的任务不能重发")
                if retry is not True or last["attempt"] > cap["maxRetries"]:
                    raise BudgetError("未明确重试或重试额度已用完")
                if (model, output, cost) != (last["model"], last["reservedOutput"], last["reservedMicroCny"]):
                    raise BudgetError("重试不能更换模型或预算")
                attempt = last["attempt"] + 1
            used = self._totals()
            if used["overruns"]:
                raise BudgetError("实际用量超过预留，暂停派发")
            if used["requests"] >= cap["maxRequests"]:
                raise BudgetError("请求额度不足")
            if used["outputTokens"] + output > cap["maxOutputTokens"]:
                raise BudgetError("输出 token 余额不足")
            if cap["maxMicroCny"] is not None and used["microCny"] + cost > cap["maxMicroCny"]:
                raise BudgetError("费用余额不足")
            now = time.time()
            if now >= cap["deadline"]:
                raise BudgetError("超过截止时间")
            cur = self._db.execute(
                "INSERT INTO attempts(task,attempt,model,reservedOutput,reservedMicroCny,"
                "startedMs,status) VALUES(?,?,?,?,?,?,'running')",
                (task, attempt, model, output, cost, int(now * 1000)),
            )
            return str(cur.lastrowid)

    def finish(self, attempt_id: str, status: str, result: dict, *,
               output: int | None = None, cost: int | None = None) -> None:
        if status not in {"success", "truncated", "failed", "timeout", "blocked", "interrupted"}:
            raise BudgetError("未知结束状态")
        for value in (output, cost):
            if value is not None:
                _integer(value)
        data = _result_json(result)
        with self._transaction():
            row = self._db.execute("SELECT * FROM attempts WHERE id=?", (attempt_id,)).fetchone()
            if row is None or str(row["id"]) != attempt_id:
                raise BudgetError("尝试编号不存在")
            if row["status"] != "running":
                if (status, data, output, cost) == (row["status"], row["result"], row["output"], row["cost"]):
                    return
                raise BudgetError("已结算的尝试不可改写")
            self._db.execute(
                "UPDATE attempts SET finishedMs=?,status=?,result=?,output=?,cost=? WHERE id=?",
                (time.time_ns() // 1_000_000, status, data, output, cost, attempt_id),
            )

    def interrupt(self) -> int:
        """Call only after acquiring the run's exclusive process lock."""
        with self._transaction():
            cur = self._db.execute(
                "UPDATE attempts SET status='interrupted',finishedMs=?,result='{}' WHERE status='running'",
                (time.time_ns() // 1_000_000,),
            )
            return cur.rowcount

    def rows(self) -> list[dict]:
        with self._lock:
            return [{**dict(r), "id": str(r["id"]),
                     "result": None if r["result"] is None else json.loads(r["result"])}
                    for r in self._db.execute("SELECT * FROM attempts ORDER BY id")]

    def close(self) -> None:
        with self._lock:
            self._db.close()
