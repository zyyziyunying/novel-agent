"""From project root. Read only the public mock report on stdin. No network."""
import hashlib
import json
from pathlib import Path
import sys

if not __debug__:
    raise SystemExit("Run without -O")
here = Path(__file__).parent
plan = json.loads((here / "plan.json").read_text())
checksum = plan.pop("digest")
wire = json.dumps(plan, sort_keys=True, ensure_ascii=False, separators=(",", ":"))
assert hashlib.sha256(wire.encode()).hexdigest() == checksum
for path, sha in plan["sources"].items():
    assert hashlib.sha256(Path(path).read_bytes()).hexdigest() == sha, path
assert plan["mode"] == "live" and plan["batch"] == "openai-l1-evidence-01"
assert plan["retries"] == 0 and plan["maxCounts"] == plan["maxGenerations"] == 16
assert (plan["inputPerCall"], plan["outputPerCall"]) == (4096, 768)
sol, astra = "gpt-6.2-sol", "gpt-6.3-astra"
fees = {sol: (20, 1, 25, 100), astra: (80, 4, 100, 400)}
reserve = {}
for m in plan["models"]:
    model = m["model"]
    rates = m["ratesTenthMicroUsd"]
    assert tuple(rates[k] for k in ("input", "cached", "cacheWrite", "output")) == fees[model]
    reserve[model] = (4096 * fees[model][2] + 768 * fees[model][3] + 9) // 10
    assert m["reserve"] == reserve[model]
assert reserve == {sol: 17920, astra: 71680}
caps = dict(unique=4, shared=4, pair=10, gap=3, short=3, injection=3)
groups = plan["matrixForPlanningOnly"]
cases = [c for g in groups for c in g["tasks"]]
assert sorted(cases) == sorted(f"{a}/{c}" for a in "CD" for c in caps)
for g in groups:
    n = sum(caps[x.split("/")[1]] for x in g["tasks"])
    assert g["perModel"] == n and g["maxMicroUsd"] == n * sum(reserve.values())
assert sum(g["perModel"] for g in groups) == 54
assert sum(g["maxMicroUsd"] for g in groups) == 4838400
tasks = plan["tasks"]
assert [t["model"] for t in tasks] == [sol, astra, astra, sol]
assert [t["case"] for t in tasks] == ["D/unique"] * 2 + ["D/shared"] * 2
assert all(t["delegate"] and not t["edit"] and t["requests"] == 4 for t in tasks)
assert sum(reserve[t["model"]] * 4 for t in tasks) == plan["maxMicroUsd"] == 716800
assert len({(t["goal"], t["text"], len(t["prior"])) for t in tasks}) == 1
assert len({t["prior"] for t in tasks}) == 2

mock = json.load(sys.stdin)
assert mock["mock"] is True and mock["complete"] and not mock["stopped"]
assert mock["counts"] == mock["generations"] == 60 and mock["heldMicroUsd"] == 0
assert len(mock["attempts"]) == 120 and len(mock["outcomes"]) == 24
assert {o["case"] for o in mock["outcomes"]} == set(cases)
summary = []
for case in cases:
    for model, (price, _, _, out) in fees.items():
        result, = [o for o in mock["outcomes"] if o["case"] == case and o["model"] == model]
        root = case + "/" + model.split("-")[-1]
        rows = [r for r in mock["attempts"] if r["root"] == root]
        counts = {r["key"]: r for r in rows if r["kind"] == "count"}
        gens = [r for r in rows if r["kind"] == "generate"]
        assert 0 < len(gens) == len(counts) <= caps[case.split("/")[1]]
        assert len(rows) == 2 * len(gens)
        assert all(r["state"] == "ok" and r["model"] == model for r in rows)
        cost, actions = 0, []
        for r in gens:
            c = counts.pop(r["key"])
            assert c["reserve"] == 0 and r["reserve"] == reserve[model]
            u = r["reported"]
            assert u["input_tokens"] == c["inputTokens"] == 600
            assert u["output_tokens"] == 100 and u["total_tokens"] == 700
            assert not any(u["input_tokens_details"].values())
            micro = (600 * price + 100 * out + 9) // 10
            assert micro == r["usage"]["microUsd"]
            cost += micro
            d = r["decision"]
            actions.append(("child/" if r["run"] != "leader" else "") + d.get("name", d["kind"]))
        assert result["children"] == (2 if case == "D/pair" else 0)
        summary.append(dict(root=root, actions=sorted(actions), result=result["kind"], microUsd=cost))
assert sum(r["microUsd"] for r in summary) == mock["knownMicroUsd"] == 330000
assert sum(len(r["actions"]) for r in summary) == 60
assert json.loads((here / "mock.json").read_text()) == summary
print("PASS: pilot 716800, matrix 4838400 microUSD. Mock only: 24 roots, 60 + 60, 330000 microUSD.")
