#!/usr/bin/env python3
"""Turns Tappy's local trace log into training data.

    python3 scripts/export-traces.py traces.jsonl --out build/training

Writes:
  kev-decisions.jsonl  Kev "labelled requests" ({"state", "questions": {"next": {type, instructions, criteria, label, src}}}),
                       the format jaredpalmer/kev's kev/data.py reads, to train a Tappy adapter for Kev 0.8B.
  planner-sft.jsonl    chat examples (system, user goal, assistant JSON plan) from planner runs that finished.

Labels:
  - a pick that led to progress or done is a positive ("tappy-model", "tappy-agreed", or "tappy-playbook" when code chose);
  - a pick with no effect or a dead end is relabelled with the pick that later worked on the same screen for the same
    request ("tappy-corrected"); without one it is left out, so no label is ever a guess.
Traces hold requests and screen text: keep the exports local. Standard library only.
"""
import argparse
import json
from pathlib import Path

NONE = "No offered answer applies, or the evidence is insufficient."
GOOD = {"progress", "complete"}
BAD = {"noEffect", "deadEnd"}


def load(path):
    decisions, plans = [], []
    for line in Path(path).read_text(encoding="utf-8").splitlines():
        if not line.strip():
            continue
        row = json.loads(line)
        if "decision" in row:
            decisions.append(row["decision"]["_0"])
        elif "plan" in row:
            plans.append(row["plan"]["_0"])
    return decisions, plans


def screen_key(d):
    return (d["app"], d["state"].get("original_request"), d["state"].get("observed_scene"), tuple(o["id"] for o in d["options"]))


def labelled(d, label, src):
    criteria = {o["id"]: o["text"] for o in d["options"]}
    criteria["none_here"] = NONE
    return {"state": d["state"], "questions": {"next": {"type": "choice", "instructions": d["instructions"],
                                                         "criteria": criteria, "label": label, "src": src}}}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("traces")
    ap.add_argument("--out", default="build/training")
    args = ap.parse_args()
    decisions, plans = load(args.traces)
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)

    worked = {}
    for d in decisions:
        if d.get("chosen") and d.get("outcome") in GOOD:
            worked.setdefault(screen_key(d), d["chosen"])

    rows, seen, counts = [], set(), {"positive": 0, "corrected": 0, "skipped": 0}
    for d in decisions:
        chosen, outcome = d.get("chosen"), d.get("outcome")
        if chosen and outcome in GOOD:
            row, kind = labelled(d, chosen, "tappy-" + d.get("source", "model")), "positive"
        elif chosen and outcome in BAD and worked.get(screen_key(d)) not in (None, chosen):
            row, kind = labelled(d, worked[screen_key(d)], "tappy-corrected"), "corrected"
        else:
            counts["skipped"] += 1
            continue
        key = json.dumps([row["state"], row["questions"]["next"]["label"]], sort_keys=True)
        if key in seen:
            continue
        seen.add(key)
        rows.append(row)
        counts[kind] += 1
    (out / "kev-decisions.jsonl").write_text("".join(json.dumps(r, ensure_ascii=False) + "\n" for r in rows), encoding="utf-8")

    sft = []
    for p in plans:
        if p.get("outcome") == "completed" and p.get("plans"):
            final = p["plans"][-1]
            sft.append({"messages": [
                {"role": "user", "content": f"Goal: {p['goal']}"},
                {"role": "assistant", "content": json.dumps({"steps": final}, ensure_ascii=False)},
            ], "planner": p.get("planner"), "replans": len(p["plans"]) - 1})
    (out / "planner-sft.jsonl").write_text("".join(json.dumps(r, ensure_ascii=False) + "\n" for r in sft), encoding="utf-8")

    print(f"decisions: {len(decisions)} → kev examples {len(rows)} "
          f"(positive {counts['positive']}, corrected {counts['corrected']}, skipped {counts['skipped']})")
    print(f"plans: {len(plans)} → planner examples {len(sft)}")
    print(f"wrote {out / 'kev-decisions.jsonl'} and {out / 'planner-sft.jsonl'}")


if __name__ == "__main__":
    main()
