#!/usr/bin/env python3
"""List, run, explicitly resume or rescore the offline S5 rehearsal."""
from __future__ import annotations

import argparse
import fcntl
import json
import os
import sqlite3
import sys
from contextlib import closing

import blind
from ledger import Ledger, safe_run
import runner
from runner import digest, read, write
import scoring
import summary


def _number(value):
    n = int(value)
    if not 0 <= n <= 10**9:
        raise argparse.ArgumentTypeError("请输入 0 至 10 亿之间的整数")
    return n


def parse(argv):
    parser = argparse.ArgumentParser(description="中文小说离线评测，固定使用本地模拟响应")
    commands = parser.add_subparsers(dest="action")
    for action in ("plan", "run", "resume", "report"):
        cmd = commands.add_parser(action)
        if action != "plan":
            cmd.add_argument("run_id")
        if action in ("run", "plan"):
            cmd.add_argument("--split", choices=runner.SPLITS, action="append")
            cmd.add_argument("--seed", default=20261229, type=_number)
            cmd.add_argument("--faults", action="store_true")
            cmd.add_argument("--max-requests", type=_number)
            cmd.add_argument("--max-output-tokens", type=_number)
            cmd.add_argument("--max-micro-cny", type=_number)
            cmd.add_argument("--seconds", type=_number, default=3600)
            cmd.add_argument("--max-retries", type=_number, default=1, choices=range(6))
        if action in ("run", "resume"):
            cmd.add_argument("--pause-after", type=_number)
        if action == "report":
            cmd.add_argument("--evidence", help="重放已冻结的人工评审版本 SHA-256")
    return parser.parse_args(argv or ["plan"])


def _packets(pack, key, forms):
    templates = blind.blank_ballots(pack)
    artifacts = {"private-key.json": key, "checks-template.json": forms}
    for n, batch in enumerate(pack["rounds"], start=1):
        ids = {t["item"] for t in batch}
        artifacts[f"blind/round{n}.json"] = {
            **{k: v for k, v in pack.items() if k != "rounds"},
            "items": batch, "templates": [f for f in templates if f["item"] in ids],
        }
    return artifacts


def _review_stats(scores, key, votes, pack, ballots):
    for dim in ("story", "role"):
        for name, aggregate in scores[dim].items():
            pairs = {t["pair"] for t in scores["tasks"] if t[dim] == name}
            subset = [b for b in ballots if key["items"][b["item"]]["pair"] in pairs]
            group = blind.score(pack, key, subset)
            aggregate["review"] = {k: group[k] for k in ("readers", "editors", "swaps")}
    scores["review"] = votes


def _snapshot(run, manifest, evidence):
    if evidence:
        data = runner.get(run, evidence)
    else:
        data = {"manifest": digest(manifest)}
        for name in ("ballots", "checks"):
            path = run / (name + ".json")
            data[name] = read(path) if path.exists() else []
    if (not isinstance(data, dict) or set(data) != {"manifest", "checks", "ballots"}
            or data["manifest"] != digest(manifest)):
        raise ValueError("评审证据与运行不符")
    return data


def report(run, manifest, data, ledger, *, stop=None, evidence=None):
    rows = ledger.rows()
    runner.verify(run, manifest, data, rows)
    seal = run / "seal.json"
    if stop is None:
        if not seal.exists():
            raise ValueError("运行未封存，需要显式 resume")
        stop = read(seal)["stop"]
    frozen = {"manifest": digest(manifest), "attempts": digest(rows), "stop": stop}
    if seal.exists() and read(seal) != frozen:
        raise ValueError("已归档的调用记录或版本被改变")
    checks = _snapshot(run, manifest, evidence)
    cases, rubric, _, _ = data
    if not isinstance(checks["checks"], list):
        raise ValueError("复核表应为列表")
    audits = []
    for check in checks["checks"]:
        if not isinstance(check, dict) or check.get("manifest") != frozen["manifest"]:
            raise ValueError("复核表与清单不符")
        audits.append({k: v for k, v in check.items() if k != "manifest"})
    scores, pairs, forms = scoring.evaluate(manifest["tasks"], rows, cases,
                                           lambda ref: runner.get(run, ref), audits)
    for form in forms:
        form["manifest"] = frozen["manifest"]
    pack, key = blind.make_pack(pairs, rubric, manifest["blindSeed"])
    ballots = checks["ballots"]
    votes = blind.score(pack, key, ballots)
    _review_stats(scores, key, votes, pack, ballots)
    for name, artifact in _packets(pack, key, forms).items():
        path = run / name
        if seal.exists() and not path.is_file():
            raise ValueError("缺少原评审包、映射或复核模板")
        write(path, artifact, frozen=True)
    write(seal, frozen, frozen=True)
    for name in ("checks", "ballots"):
        distinct = {digest(entry): entry for entry in checks[name]}
        checks[name] = [distinct[k] for k in sorted(distinct)]
    snapshot = runner.put(run, checks)
    result = {"run": run.name, "mode": manifest["mode"], **frozen, "evidence": snapshot,
              "priceVersion": manifest["config"]["priceVersion"], "budget": ledger.totals(),
              "versions": manifest["versions"], **scores}
    write(run / "report.json", result)
    runner.write_text(run / "report.md", summary.render(result, rubric))
    return {"run": run.name, "stop": stop, "evidence": snapshot, **scores["overall"],
            "budget": result["budget"], "ballots": votes["ballots"],
            "说明": "模拟用量与参考金额。人工缺评为未测，零分母不适用。详见私有 report.json。"}


def execute(args, root=runner.ROOT):
    data = runner.load()
    if args.action == "plan":
        with runner.Adapter() as adapter:
            return runner.plan(args, data, adapter.call({"op": "describe"}))
    new = args.action == "run"
    offline = args.action == "report"
    run = safe_run(root, args.run_id, create=new)
    with (run / ".s5-run").open("rb") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if new:
            with runner.Adapter() as adapter:
                manifest = runner.plan(args, data, adapter.call({"op": "describe"}))
                runner.freeze(run, manifest, data[0])
                with closing(Ledger(run / "ledger.sqlite", digest(manifest), manifest["limits"])) as ledger:
                    return _run(run, manifest, data, ledger, adapter, args)
        manifest = read(run / "manifest.json")
        with closing(Ledger(run / "ledger.sqlite", digest(manifest), manifest["limits"],
                            create=False, readonly=offline)) as ledger:
            if offline:
                return report(run, manifest, data, ledger, evidence=args.evidence)
            if (run / "seal.json").exists():
                raise ValueError("该轮已封存，只能用 report 离线复算")
            runner.verify(run, manifest, data, ledger.rows())
            with runner.Adapter() as adapter:
                return _run(run, manifest, data, ledger, adapter, args)


def _run(run, manifest, data, ledger, adapter, args):
    stop = runner.dispatch(run, manifest, data, ledger, adapter, args.pause_after)
    if stop == "已暂停":
        return {"run": run.name, "stop": stop, "budget": ledger.totals()}
    return report(run, manifest, data, ledger, stop=stop)


def main():
    os.umask(0o077)
    try:
        result = execute(parse(sys.argv[1:]))
        print(json.dumps(result, ensure_ascii=False, indent=2))
    except (ValueError, KeyError, TypeError, OSError, sqlite3.Error) as error:
        # Never dump raw model messages, review forms or local file paths.
        message = str(error) if type(error) is ValueError else type(error).__name__
        print("评测已停止，请检查清单、文件完整性和运行锁。", message, file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
