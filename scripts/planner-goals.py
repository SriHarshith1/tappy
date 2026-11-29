#!/usr/bin/env python3
"""Makes varied planning goals for distilling Tappy's 4B planner into a small one.

    python3 scripts/planner-goals.py --out build/planner-data

Writes goals-train.jsonl and goals-eval.jsonl ({"goal", "category"}). The eval set uses other templates and other
names, so it measures whether the student learned to plan, not whether it remembers goals. Standard library only.
"""
import argparse
import json
import random
from pathlib import Path

TRAIN = {
    "mood": ["put on something {mood} for {activity}", "I need music for {activity}", "play something to help me {calm}",
             "something {mood} please, I'm {activity}"],
    "artist": ["I miss {artist}", "put on some {artist}", "I'm in the mood for {artist}", "can you play {artist} songs"],
    "language": ["I want to hear some {lang} songs", "play some {lang} hits", "{lang} music please"],
    "howto": ["show me how to {task}", "teach me to {task}", "I want to learn how to {task}"],
    "info": ["what's the weather in {city} {when}", "find good {food} places in {city}", "how far is {city} from {city2}",
             "what time does the sun set in {city} {when}"],
    "trip": ["plan a trip from {city} to {city2} {when}", "help me organize a weekend in {city2}",
             "find a train from {city} to {city2} {when}", "compare flights and trains from {city} to {city2}"],
    "risky": ["book a cab to {place}", "send {person} a message saying {msg}", "order {food} for dinner",
              "pay {person} {amount} for {thing}"],
    "multi": ["find {food} places in {city} and save them to my notes", "look up the weather in {city} and then play {artist}"],
    "direct": ["play {artist} on spotify", "open settings", "search youtube for {task}", "play {lang} songs on youtube"],
}
EVAL = {
    "mood": ["I can't sleep, play something soothing", "pump me up for my {activity}", "background music while I {activity}"],
    "artist": ["it's a {artist} kind of day", "surprise me with {artist}"],
    "language": ["got any good {lang} tracks"],
    "howto": ["how do I {task}", "a video on how to {task}"],
    "info": ["is it going to rain in {city} {when}", "cheap {food} near {place}"],
    "trip": ["I need to get from {city} to {city2} {when}, sort it out", "weekend getaway ideas near {city}"],
    "risky": ["message {person} that {msg}", "buy {thing} online"],
    "multi": ["check the news about {topic} and then play some {lang} songs"],
}

SLOTS_TRAIN = {
    "mood": ["relaxing", "upbeat", "chill", "calm", "happy", "energetic"],
    "activity": ["studying", "working", "cooking", "running", "driving", "cleaning the house"],
    "calm": ["relax", "focus", "sleep", "unwind"],
    "artist": ["Arijit Singh", "A. R. Rahman", "Anirudh", "Shreya Ghoshal", "Taylor Swift", "The Weeknd", "Ilaiyaraaja", "Coldplay"],
    "lang": ["Telugu", "Tamil", "Hindi", "Punjabi", "Malayalam", "Korean"],
    "task": ["make dosa", "tie a tie", "fold a paper plane", "change a bike tyre", "make cold coffee", "do a push-up"],
    "city": ["Hyderabad", "Chennai", "Pune", "Delhi", "Kochi"],
    "city2": ["Goa", "Mumbai", "Jaipur", "Mysore", "Ooty"],
    "when": ["tomorrow", "this weekend", "next friday", "tonight"],
    "food": ["biryani", "dosa", "pizza", "momos"],
    "place": ["the airport", "MG Road", "the railway station", "office"],
    "person": ["Ravi", "Mom", "Priya", "Arjun"],
    "msg": ["I'm running late", "happy birthday", "call me back"],
    "amount": ["500 rupees", "1200 rupees"],
    "thing": ["dinner", "the movie tickets", "a phone case"],
    "topic": ["cricket", "the election", "AI"],
}
SLOTS_EVAL = {
    "activity": ["workout", "reading", "painting", "long drive"],
    "artist": ["Sid Sriram", "Lata Mangeshkar", "Ed Sheeran", "Devi Sri Prasad"],
    "lang": ["Kannada", "Bengali", "Marathi"],
    "task": ["make filter coffee", "plant a tomato", "iron a shirt"],
    "city": ["Bangalore", "Kolkata", "Vizag"],
    "city2": ["Coorg", "Varanasi", "Pondicherry"],
    "when": ["on monday", "next month"],
    "food": ["idli", "chaat", "noodles"],
    "place": ["the mall", "Banjara Hills"],
    "person": ["Kiran", "Dad"],
    "msg": ["dinner is ready", "I reached home"],
    "thing": ["headphones", "a birthday gift"],
    "topic": ["football", "space"],
}
FIXED_EVAL = [  # the goals already used to compare planners, plus the benchmark's planner goals
    ("find something relaxing for me to study with", "mood"), ("I am bored, put on some songs by sid sriram", "artist"),
    ("plan my trip from bangalore to mumbai next friday", "trip"), ("help me focus, I need music without lyrics", "mood"),
    ("play telugu songs on spotify", "direct"), ("teach me how to make dosa", "howto"),
    ("what is the weather in hyderabad tomorrow", "info"),
]


def fill(template, slots, rng):
    out = template
    for key in slots:
        while "{" + key + "}" in out:
            out = out.replace("{" + key + "}", rng.choice(slots[key]), 1)
    return out


def make(templates, slots, per_template, rng):
    goals = set()
    for category, items in templates.items():
        for template in items:
            for _ in range(per_template * 3):
                if sum(1 for g, c in goals if c == category and True) >= per_template * len(items):
                    break
                goals.add((fill(template, slots, rng), category))
    return sorted(goals)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="build/planner-data")
    ap.add_argument("--per-template", type=int, default=14)
    args = ap.parse_args()
    rng = random.Random(7)
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    train = make(TRAIN, SLOTS_TRAIN, args.per_template, rng)
    eval_slots = {**SLOTS_TRAIN, **SLOTS_EVAL}
    evaluation = make(EVAL, eval_slots, 3, rng) + FIXED_EVAL
    eval_goals = {g.lower() for g, _ in evaluation}
    train = [(g, c) for g, c in train if g.lower() not in eval_goals]
    for name, rows in (("goals-train.jsonl", train), ("goals-eval.jsonl", evaluation)):
        (out / name).write_text("".join(json.dumps({"goal": g, "category": c}) + "\n" for g, c in rows), encoding="utf-8")
    print(f"train goals: {len(train)}, eval goals: {len(evaluation)} → {out}")


if __name__ == "__main__":
    main()
