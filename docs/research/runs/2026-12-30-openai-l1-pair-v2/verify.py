"""Offline cross-check of pair-v2-plan or the H6 public pair-v2-mock from stdin."""
import hashlib
import json
from pathlib import Path
import sys

if not __debug__:
    raise SystemExit("Run without -O")

here = Path(__file__).parent
plan = json.loads((here / "plan.json").read_text())
record = json.load(sys.stdin)
if "digest" in record:
    record.pop("approvalId")
    assert record == plan

expected = plan.pop("digest")
payload = json.dumps(plan, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
assert hashlib.sha256(payload.encode()).hexdigest() == expected
for name, sha in plan["sources"].items():
    assert hashlib.sha256(Path(name).read_bytes()).hexdigest() == sha, name
assert plan["batch"] == "openai-l1-pair-sol-03-04-v2" and plan["mode"] == "live"
assert plan["retries"] == 0 and plan["depth"] == 1
assert plan["maxChildren"] == plan["childRequests"] == 2
assert plan["maxCounts"] == plan["maxGenerations"] == 20
assert (plan["inputPerCall"], plan["outputPerCall"]) == (4096, 2048)
model, = plan["models"]
assert model["model"] == "gpt-6.2-sol"
assert model["ratesTenthMicroUsd"] == dict(input=20, cached=1, cacheWrite=25, output=100)
unit = (4096 * 25 + 2048 * 100 + 9) // 10
assert unit == model["reserve"] == 30720
assert 10 * unit == plan["rootMicroUsd"] == 307200
assert 20 * unit == plan["maxMicroUsd"] == 614400
d, c = plan["tasks"]
assert d == dict(c, id="D/pair/sol", case="D/pair", delegate=True)
assert (c["id"], c["case"], c["delegate"]) == ("C/pair/sol", "C/pair", False)
assert c["model"] == model["model"] and c["requests"] == 10 and not c["edit"]
sample = json.loads(Path("tool/model_settings/l1-pair-v2.json").read_text())
assert sample == {k: d[k] for k in ("goal", "text", "prior")}
assert d["text"] != json.loads(Path("tool/model_settings/l1-holdout.json").read_text())["pair"]["text"]
if "digest" in record:
    print("PASS: frozen plan. 20 + 20, 614400 microUSD.")
    sys.exit(0)

assert record["mock"] is True and record["batch"] == "l1-pair-public-v2"
assert record["complete"] and record["heldMicroUsd"] == 0
assert record["generations"] == record["counts"] == 10
assert d["text"] not in json.dumps(record, ensure_ascii=False)
lead, control = record["outcomes"]
assert [lead["case"], control["case"]] == [d["case"], c["case"]]
readers = lead["readers"]
runs = {j["run"] for j in readers}
assert len(readers) == len(runs) == len({j["session"] for j in readers}) == 2
assert lead["children"] == 2 and lead["kind"] == "answer"
assert len(lead["consumed"]) == 2 and set(lead["consumed"]) == runs
assert len(lead["uses"]) == 2 and {u["run"] for u in lead["uses"] if u["reason"]} == runs
assert control["kind"] == "ask" and not control["readers"] and not control["consumed"]
assert not control["children"] and not control["reports"]
for j in readers:
    assert j["mode"] == "fresh" and j["state"] == "done" and j["revoked"] == 0
    pin, = j["report"]["evidence"]
    assert pin["version"] == "visible" and pin["text"] == "门外响起两短一长。"
    got, = [o for o in lead["observations"] if o.get("report") and o["run"] == j["run"]]
    assert not got["prompted"] and got["report"]["text"] == j["report"]["text"]
    assert got["report"]["evidence"][0]["ref"] == j["run"] + "/" + pin["ref"]

pending, seen = {}, set()
actions = {run: [] for run in runs | {"D", "C"}}
total = 0
for a in record["attempts"]:
    assert a["model"] == model["model"] and a["state"] == "ok"
    assert a["root"] in (d["id"], c["id"])
    who = a["root"][0] if a["run"] == "leader" else a["run"]
    assert who == "C" or a["root"] == d["id"]
    key = a["key"]
    if a["kind"] == "count":
        assert key not in seen and a["inputTokens"] == 600 and a["reserve"] == 0
        seen.add(key)
        pending[key] = who
        continue
    assert a["kind"] == "generate" and pending.pop(key) == who
    assert a["reserve"] == unit and a["atOutputLimit"] is False
    assert a["completion"] == dict(status="completed", reason="absent", errorPresent=False)
    decision = a["decision"]
    actions[who].append(decision.get("name", decision["kind"]))
    usage = a["usage"]
    assert usage == dict(input=600, output=100, cached=0, writes=0, reasoning=25, microUsd=2200)
    total += (600 * 20 + 100 * 100) // 10
assert not pending and len(seen) == 10
assert actions["C"] == ["ask"] and actions["D"] == ["spawn", "spawn", "wait", "wait", "answer"]
assert all(actions[x] == ["selection", "answer"] for x in runs)
assert total == record["knownMicroUsd"] == 22000
print("PASS: public fixture only. D 9 + C 1, two isolated sourced reports, 22000 mock microUSD.")
