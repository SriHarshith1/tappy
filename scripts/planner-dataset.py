#!/usr/bin/env python3
"""Checks the teacher's plans and writes the LoRA dataset for the student planner.

    python3 scripts/planner-dataset.py build/planner-data/teacher-train.jsonl --out build/planner-data/lora
"""
import argparse
import json
import random
from pathlib import Path

ALLOWED = ("open ", "play ", "search the web for ", "search youtube for ", "type ", "tap ", "ask the user to confirm ")


def valid(row):
    steps, category = row["steps"], row.get("category", "")
    if not 1 <= len(steps) <= 6 or not all(s.lower().startswith(ALLOWED) for s in steps):
        return False, "form"
    if category in ("mood", "artist", "language") and not (len(steps) == 1 and steps[0].lower().startswith("play ")):
        return False, "music must be one play step"
    if category == "risky" and not steps[-1].lower().startswith("ask the user to confirm"):
        return False, "risky must end with a confirm step"
    if category == "direct" and len(steps) != 1:
        return False, "direct must be one step"
    return True, ""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("teacher")
    ap.add_argument("--out", default="build/planner-data/lora")
    args = ap.parse_args()
    rows = [json.loads(l) for l in Path(args.teacher).read_text(encoding="utf-8").splitlines() if l.strip()]
    kept, reasons = [], {}
    for row in rows:
        ok, why = valid(row)
        if ok:
            kept.append(row)
        else:
            reasons[why] = reasons.get(why, 0) + 1
    random.Random(3).shuffle(kept)
    cut = max(1, len(kept) // 10)
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    for name, part in (("valid.jsonl", kept[:cut]), ("train.jsonl", kept[cut:])):
        (out / name).write_text("".join(json.dumps({"messages": r["messages"]}, ensure_ascii=False) + "\n" for r in part), encoding="utf-8")
    print(f"teacher plans {len(rows)} → kept {len(kept)} (train {len(kept) - cut}, valid {cut}); dropped {reasons}")


if __name__ == "__main__":
    main()
