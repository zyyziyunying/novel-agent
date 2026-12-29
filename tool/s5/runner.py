"""S5 frozen, offline-only experiment runner. No workbench client or live mode."""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import tempfile
import time

import samples
import scoring
from ledger import BudgetError

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
ROOT = REPO / ".local" / "evaluations"
BRIDGE = REPO / "agent/tool/s5_fixture.dart"
SIDES = ("left", "right")
SPLITS = ("public", "dev", "calibration", "holdout")


def encoded(data):
    return json.dumps(data, sort_keys=True, separators=(",", ":"), ensure_ascii=False,
                      allow_nan=False).encode()


def digest(data):
    return hashlib.sha256(encoded(data)).hexdigest()


def read(path):
    def unique(pairs):
        if len(dict(pairs)) != len(pairs):
            raise ValueError("JSON 中出现重复字段")
        return dict(pairs)
    return json.loads(path.read_bytes(), object_pairs_hook=unique)


def write(path, data, *, frozen=False):
    if frozen and path.exists():
        if encoded(read(path)) != encoded(data):
            raise ValueError("已冻结文件与复算结果不一致")
        return
    write_text(path, json.dumps(data, ensure_ascii=False, indent=2, sort_keys=True,
                                allow_nan=False) + "\n")


def write_text(path, text):
    path.parent.mkdir(exist_ok=True, mode=0o700)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        f.write(text.encode())
        f.flush()
        os.fsync(f.fileno())
    os.replace(f.name, path)


def put(run, obj):
    key = digest(obj)
    write(run / "objects" / (key + ".json"), obj, frozen=True)
    return key


def get(run, key):
    if not isinstance(key, str) or not re.fullmatch("[a-f0-9]{64}", key):
        raise ValueError("内容引用格式无效")
    data = read(run / "objects" / (key + ".json"))
    if digest(data) != key:
        raise ValueError("归档内容已改变")
    return data


def versions(cases, rubric, drafts):
    files = [BRIDGE, REPO / "pubspec.lock", *HERE.glob("*.py")]
    for root in ("agent/lib", "packages/novel_contracts/lib"):
        files.extend((REPO / root).rglob("*.dart"))
    hashes = {str(f.relative_to(REPO)): hashlib.sha256(f.read_bytes()).hexdigest()
              for f in files if not f.name.startswith("test_")}
    return {"code": digest(hashes), "cases": digest(cases), "rubric": digest(rubric),
            "drafts": digest(drafts), "protocol": "s5-offline-1"}


class Adapter:
    """A single local Genkit process with a fixed mock transport and no API key."""
    def __enter__(self):
        env = {k: os.environ[k] for k in ("PATH", "HOME", "TMPDIR", "LANG", "FLUTTER_ROOT",
                                          "PUB_CACHE") if k in os.environ}
        self.proc = subprocess.Popen(["dart", str(BRIDGE)], cwd=REPO, env=env,
                                     text=True, encoding="utf-8", stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE)
        return self

    def __exit__(self, *args):
        self.proc.stdin.close()
        self.proc.stdout.close()
        try:
            self.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()

    def call(self, payload):
        self.proc.stdin.write(encoded(payload).decode() + "\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        if not line:
            raise ValueError("本地适配器退出，保留未结算预留")
        return json.loads(line)


def load():
    cases, rubric = samples.load_samples()
    drafts = samples.load_drafts(cases)
    return {c["id"]: c for c in cases}, rubric, drafts, versions(cases, rubric, drafts)


def allocation(config, role):
    params = config["roles"][role]["parameters"]
    model, limit = params["model"], params["maxOutputTokens"]
    rates = config["rates"][model]
    # The transport always supplies these synthetic counts or omits usage.
    # This bound would not apply to an actual provider.
    if config["mockOutput"] > limit:
        raise ValueError("模拟用量高于输出限额")
    return model, limit, config["mockInput"] * rates["miss"] + limit * rates["output"]


def schedule(cases, splits, seed, faults):
    selected = [case for case in cases.values() if case["split"] in splits]
    tasks = []
    for case in sorted(selected, key=lambda c: digest([seed, c["id"]])):
        cid = case["id"]
        pair = cid + "/1"
        for group in sorted(SIDES, key=lambda g: digest([seed, cid, g])):
            task = {"id": pair + "/" + group, "group": group, "pair": pair, "round": 1,
                    "case": cid, "inputRef": digest(case["prompt"]),
                    **{k: case[k] for k in ("story", "split", "role", "chapter")}}
            task["fault"] = "success"
            if faults:
                task["fault"] = ("retry", "failed", "blocked", "timeout", "unknown",
                                 "truncated")[len(tasks)] if len(tasks) < 6 else "success"
            tasks.append(task)
    if not tasks:
        raise ValueError("未选择题目")
    return tasks


def plan(args, data, config):
    cases, _, _, revision = data
    splits = args.split or list(SPLITS[:-1])
    tasks = schedule(cases, splits, args.seed, args.faults)
    slots = [allocation(config, t["role"]) for t in tasks]
    repeat = 1 + args.max_retries
    upper = {"maxRequests": len(slots) * repeat, "maxOutputTokens": sum(s[1] for s in slots) * repeat,
             "maxMicroCny": sum(s[2] for s in slots) * repeat}
    caps = {"maxRequests": args.max_requests, "maxOutputTokens": args.max_output_tokens,
            "maxMicroCny": args.max_micro_cny}
    limits = {k: v if v is not None else upper[k] for k, v in caps.items()}
    limits.update(deadline=int(time.time()) + args.seconds, maxRetries=args.max_retries,
                  models=sorted({s[0] for s in slots}), allowUnpriced=False)
    return {"mode": "fixture-only", "versions": revision, "python": sys.version.split()[0],
            "priceUnit": "micro-CNY per token", "paidRequests": 0,
            "batchSeconds": args.seconds,
            "seed": args.seed, "splits": splits, "faults": args.faults, "tasks": tasks,
            "config": config, "limits": limits, "syntheticUpperBound": upper,
            "groups": {"left": "fixture-0", "right": "fixture-1"},
            "retryPolicy": "立即重试失败、截断、超时或中断，成功与拦截终止",
            "judges": "无预填评委，人工复核、读者和编辑分开，第二轮只核对换位"}


def freeze(run, manifest, cases):
    manifest.update(run=run.name, blindSeed=secrets.token_hex(32))
    for t in manifest["tasks"]:
        put(run, cases[t["case"]]["prompt"])
    write(run / "manifest.json", manifest, frozen=True)


def _fault(task, attempt):
    fault = task["fault"]
    if fault == "retry":
        return "truncated" if attempt == 1 else "success"
    return fault


def _scope(manifest_id, task, index):
    return digest([manifest_id, task["id"], index, task["inputRef"]])


def _checkpoint(rows):
    # The last reservation may settle before the next checkpoint is written.
    # Its identity and the entire preceding prefix must nevertheless survive.
    running = rows[-1] if rows and rows[-1]["status"] == "running" else None
    fixed = rows[:-1] if running else rows
    return {"count": len(fixed), "prefix": digest(fixed),
            "reserved": _reservation(running) if running else None}


def _reservation(row):
    return digest({k: row[k] for k in ("id", "task", "attempt", "model", "startedMs",
                                       "reservedOutput", "reservedMicroCny")})


def checkpoint(run, ledger):
    write(run / "checkpoint.json", _checkpoint(ledger.rows()))


def _validate_checkpoint(run, rows):
    path = run / "checkpoint.json"
    # No dispatch is possible before the first checkpoint.
    if not path.exists() and not rows:
        return
    state = read(path)
    count = state["count"]
    if (not count <= len(rows) <= count+1 or state["prefix"] != digest(rows[:count])
            or (state["reserved"] is not None and
                (len(rows) == count or state["reserved"] != _reservation(rows[count])))
            or (state["reserved"] is None and len(rows) > count
                and rows[count]["status"] not in ("running", "interrupted"))):
        raise ValueError("账本与最近一次派发或结算的摘要不匹配")


def _check_messages(messages, prompt):
    if not isinstance(messages, list) or [m["role"] for m in messages] != ["system", "user", "system"]:
        raise ValueError("消息记录结构异常")
    parts = messages[1]["content"]
    if len(parts) != 1 or parts[0]["type"] != "text":
        raise ValueError("生成消息格式不匹配")
    content = json.loads(parts[0]["text"])
    context = dict(prompt)
    instruction = context.pop("instruction")
    if "original" in context:
        context["selection"] = context["original"][context["start"]:context["end"]]
    if (set(content) != {"task", "context", "authorInstruction"} or content["context"] != context
            or not content["authorInstruction"].startswith(instruction + "\n")):
        raise ValueError("消息和本题允许的生成输入不符")


def verify(run, manifest, data, rows):
    _validate_checkpoint(run, rows)
    cases, _, drafts, revision = data
    if (manifest["mode"] != "fixture-only" or manifest["run"] != run.name
            or manifest["versions"] != revision
            or manifest["tasks"] != schedule(cases, manifest["splits"], manifest["seed"], manifest["faults"])):
        raise ValueError("运行、代码、样本、规则或任务版本不匹配")
    config = manifest["config"]
    manifest_id = digest(manifest)
    history = scoring.histories(manifest["tasks"], rows)
    for t in manifest["tasks"]:
        prompt = get(run, t["inputRef"])
        model, limit, amount = allocation(config, t["role"])
        for row in history[t["id"]]:
            if (row["model"], row["reservedOutput"], row["reservedMicroCny"]) != (model, limit, amount):
                raise ValueError("预留与冻结配置不匹配")
            if row["status"] in ("interrupted", "running"):
                if row["result"] or row["cost"] is not None or row["output"] is not None:
                    raise ValueError("未结算记录异常")
                continue
            result = row["result"]
            if result["scope"] != _scope(manifest_id, t, row["attempt"]):
                raise ValueError("拒绝跨组或跨尝试结果")
            messages = get(run, result["messagesRef"])
            _check_messages(messages, prompt)
            attempt = result["usage"]["attempt"]
            if (not messages or attempt["role"] != t["role"] or not attempt["sent"]
                    or attempt["parameterDigest"] != config["roles"][t["role"]]["parameterDigest"]):
                raise ValueError("调用记录与冻结角色不匹配")
            fault = _fault(t, row["attempt"])
            expected = "success" if fault == "unknown" else fault
            counts = (result["usage"].get("inputTokens"), result["usage"].get("outputTokens"))
            required = ((None, None) if fault in ("timeout", "unknown")
                        else (config["mockInput"], config["mockOutput"]))
            if counts != required:
                raise ValueError("模拟用量与预定故障不一致")
            if row["status"] != expected:
                raise ValueError("模拟返回与冻结的故障脚本不符")
            if expected in ("success", "truncated"):
                draft = drafts[t["case"]][SIDES.index(t["group"])]
                if get(run, result["outputRef"]) != (draft[:30] if expected == "truncated" else draft):
                    raise ValueError("缺输出或跨组误用样稿")
            if settlement(config, t, result["usage"]) != (row["output"], row["cost"]):
                raise ValueError("费用与用量不一致")
    return history


def settlement(config, task, usage):
    if "outputTokens" not in usage:
        return None, None
    model = config["roles"][task["role"]]["parameters"]["model"]
    rate = config["rates"][model]
    amount = usage["inputTokens"] * rate["miss"] + usage["outputTokens"] * rate["output"]
    if (usage["priceVersion"] != config["priceVersion"]
            or round(usage["estimatedCost"] * 1_000_000) != amount):
        raise ValueError("价格版本或金额不匹配")
    return usage["outputTokens"], amount


def dispatch(run, manifest, data, ledger, adapter, pause_after):
    config = manifest["config"]
    if adapter.call({"op": "describe"}) != config:
        raise ValueError("本机 SDK 或角色配置已变化，不能续跑")
    ledger.interrupt()
    checkpoint(run, ledger)
    history = verify(run, manifest, data, ledger.rows())
    sent = 0
    for task in manifest["tasks"]:
        previous = history[task["id"]]
        if previous and previous[-1]["status"] in ("success", "blocked"):
            continue
        model, limit, amount = allocation(config, task["role"])
        for i in range(len(previous) + 1, manifest["limits"]["maxRetries"] + 2):
            if pause_after is not None and sent >= pause_after:
                return "已暂停"
            request = {"role": task["role"], "prompt": get(run, task["inputRef"]),
                       "digest": config["roles"][task["role"]]["parameterDigest"],
                       "reply": data[2][task["case"]][SIDES.index(task["group"])],
                       "fault": _fault(task, i)}
            try:
                token = ledger.reserve(task["id"], model, limit, amount, retry=i > 1)
            except BudgetError as error:
                return str(error)
            checkpoint(run, ledger)
            reply = adapter.call(request)
            sent += 1
            usage = reply["usage"]
            result = {"scope": _scope(digest(manifest), task, i),
                      "messagesRef": put(run, reply["messages"]), "usage": usage}
            if "text" in reply:
                result["outputRef"] = put(run, reply["text"])
            output, cost = settlement(config, task, usage)
            ledger.finish(token, reply["status"], result, output=output, cost=cost)
            checkpoint(run, ledger)
            if reply["status"] in ("success", "blocked"):
                break
    return "已结束"
