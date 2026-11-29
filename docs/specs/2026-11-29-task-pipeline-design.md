# Task pipeline: classify, cache, Kev loop, evals, telemetry

Date: 2026-11-29
Status: implemented (Core, tests). Hands and App targets type-check; not run on a device.
Note: the app was renamed from Computah Mobile to Tappy on 2026-11-29. Code module names keep the first name.
Source: the "Revised flow" whiteboard (Computah Mobile architecture board)

## Goal

Put a pipeline around the existing `AgentLoop` so that Computah:

1. sorts every request before it acts,
2. replays tasks it already knows without a model call,
3. asks the user before risky work,
4. stops after a fixed number of failed tries,
5. sends anonymous telemetry that helps to improve the agent for all users.

The `AgentLoop` (observe → decide → confirm → act → verify) stays the core. It does not change its behavior.

## Flow

```
voice → speech to text → classify
   ├─ one-off / research ───────────────────────────────┐
   ├─ safe and repeatable ──┐                           │
   └─ needs review → user approves plan ─┐              │
                                         ▼              │
                                 recipe in cache?       │
                          hit ─┘           └─ miss      │
                           ▼                   ▼        ▼
                 replay recipe ──diverged──▶ Kev loop (max 3 tries)
                           │                   │
                           ▼                   ▼
                     evals: task done? ◀───────┘
                  done ─┘        └─ not done after 3 tries → "not in my current capabilities"
                    ▼
        save recipe (not for one-off) → telemetry
```

## Components

All new code is in `Sources/ComputahMobileCore/Pipeline/`. It is pure Swift with no UIKit, so `swift test` covers it on the Mac.

### 1. TaskClassifier

Output: `TaskClass` = `oneOff`, `safe` or `needsReview`.

- **Rules first.** Risky words (pay, buy, book, send, delete, transfer, ticket, flight, train, hotel, message, email …) always give `needsReview`. Research words (research, find out, explain, compare, summarize, write, draft, ask Claude or ChatGPT …) give `oneOff`. Rules can never be overruled to a lower risk.
- **Then Kev**, when a model is configured. Kev answers one choice question. Kev can raise the risk (`safe` → `needsReview`) or mark `safe` as `oneOff`. Kev cannot lower `needsReview`.
- **Low confidence.** If Kev's confidence is under 0.6 for a `safe` answer, the result is `needsReview`.
- If Kev fails (network, quota), the rules result stands.

### 2. Recipe and RecipeStore (the cache)

A recipe is the navigation of a task that succeeded, with the request values replaced by slots.

- `template`: the normalized request with slots, for example `play {s0} on spotify`.
- `steps`: `openApp`, `openLink(id, text?)`, `tap(match)`, `type(match, text)`, `submit(match)`, `swipe`, `back`, `home`.
- `ElementMatch` = element role + label. Element IDs change between snapshots, so the replay finds elements by role and label.
- `RecipeText` = `literal(String)` or `slot(String)`.

Template building: each typed or link value comes from a span of the request (the loop only types source spans). The builder finds that span in the request tokens and replaces it with `{sN}`. The same value gives the same slot.

Matching: the normalized request tokens are matched against the template tokens. A slot takes one or more tokens. The slot value is the original text of those tokens, with wrapping quotes removed.

Storage: `RecipeStore` protocol. `MemoryRecipeStore` for tests, `FileRecipeStore` (one JSON file in the App Group container) on the phone. Saving a recipe with the same template replaces the old one and keeps its use count.

Scope (decision): recipes are saved for `safe` and `needsReview` tasks. They are never saved or looked up for `oneOff` tasks.

### 3. RecipeReplayer

Runs the recipe steps on the current screen, with no model call.

- Before each step it takes a snapshot and finds the element by `ElementMatch`. If the element is not there (sold out, pop-up, app update), the replay **diverges**. It returns the steps it already did, and the Kev loop continues from that screen with that progress.
- Every step still goes through `SafetyPolicy.needsConfirmation` and the `ConfirmationGate`. So a cached booking still stops at the payment tap.
- A declined confirmation ends the task. It does not fall back to Kev.

### 4. Plan review (needs review only)

Before any action, the pipeline asks the gate once:
- with a recipe: "follow this plan: open MakeMyTrip, type “Mumbai” into …, …?"
- without a recipe: "start on “book a train to Mumbai”? I will ask again before I pay, book or send."

If the user says no, the outcome is `declined` and nothing is touched. Risky taps inside the run still ask again.

### 5. Evals: task done?

- Kev path: the loop's existing verify step (`complete` / `progress` / `no_effect`) is the eval. The loop returns `completed` only after a `complete` verify.
- Cache path: `TaskEvaluator` asks the model once: "Does the screen now show the whole request done?" If not, the Kev loop continues from there (this uses attempt 1).

### 6. Retries (decision: continue from the current screen)

The Kev loop runs at most 3 attempts. Only an `uncertain` outcome starts a new attempt. `declined`, `cancelled` and `failed` end the task at once. Each new attempt starts on the current screen and keeps the list of steps that worked. After 3 attempts the outcome is `uncertain("That is not in my current capabilities yet.")`.

### 7. Telemetry (decision: anonymous, collected from all users)

Goal: improve the agent from real use, with no user data.

`TelemetryRecord` holds:
- a random install ID (a UUID made on first run, not linked to the Apple ID or the phone),
- the task class, the path (`cache`, `kev`, `cache+kev`), the attempt count,
- the outcome kind (`completed`, `uncertain`, `declined`, `cancelled`, `failed`),
- the duration and the model name,
- the step list as **shapes only**: action kind, element role, app bundle ID, and whether a confirmation was asked.

It **never** holds the request text, typed text, slot values, element labels, or screen text.

Delivery:
- `TelemetryQueue` appends each record as one JSON line to a local file.
- `TelemetryUploader` sends the queue in batches over HTTPS and clears the lines it sent. Upload is **off** until both `COMPUTAH_SUPABASE_URL` and `COMPUTAH_SUPABASE_PUBLISHABLE_KEY` are set.
- A batch that gets 409 (duplicate, from an earlier send that landed) or 400 (a row the table refuses) is sent again one record at a time. Stored, duplicate and refused rows all leave the queue, so one row can never block it. Other errors keep the rows for the next flush (every 5 minutes).

Backend (decision: Supabase table), in `supabase/telemetry.sql`:
- Table `public.telemetry_runs`. The columns match the record's JSON keys (`install_id`, `ran_at`, `task_class` …).
- Check constraints limit every column: enums for class, path and outcome, length limits, at most 100 steps and 16 KB of step JSON.
- RLS is on. The `anon` role (the app, with the publishable key `sb_publishable_…` in the `apikey` header) has INSERT only, with no SELECT, UPDATE or DELETE. New tables are not exposed to the Data API by default (changelog 2026-04-28), so the SQL grants INSERT explicitly.
- View `public.telemetry_failures` (`security_invoker`, no anon grant) lists failed runs for new eval cases.
- Known risk: the publishable key ships in the app, so anyone can insert rows that pass the checks. If spam appears, move the insert behind an Edge Function with rate limits.

## Revision: the decide step is a menu (2026-11-29, after a live Kev 0.8B run)

A live run showed that Kev 0.8B cannot answer the original six questions at once (route, action, app, link,
value start, value end). It answered "none" to the abstract route question and picked the app name as the search words.

The decide step now works like this:

1. **Code parses the request** (`ParsedRequest`): the app it names (catalog names and aliases) and the search words
   (the request minus the command word, the app name and filler words): "play telugu songs on spotify" → Spotify,
   "telugu songs".
2. **Code builds a menu** (`ActionMenu`) of at most 8 concrete next steps plus "done": "Search Spotify for “telugu songs”",
   "Open Spotify", "Tap the cell “Top Telugu Hits”" … ranked by simple rules (named app, shared words with the request,
   search controls only until the search words are used). A step that already worked is not offered again.
3. **The model answers one question**: which item. The answer maps straight to an action.
4. **Agreement rule**: if the model picks `none_here` by less than 0.1 and its best real item is the code's top item,
   the loop takes that item. Risky items still go through the gate.
5. **The screen overrules verify**: a visible change is progress; an unchanged screen is no effect.
6. **Wire order**: the client sends options in menu order with `none_here` last, and the request before the screen.
   Kev 0.8B answered "none" when keys were sorted alphabetically.
7. **Classifier**: "unsure" now means the top answer leads the runner-up by less than 0.1 (`ChoiceAnswer.margin`),
   because small models report low absolute numbers.

Live result (Kev 0.8B, simulated phone, "play telugu songs on spotify"): it searches Spotify correctly, and once it
tapped a Telugu playlist. On the results and playlist screens its top pick is only about 0.2 among 9 items, so it is
not reliable inside apps yet. Next: compare models (Apple Foundation Models, TinyJev 0.6B) on the same tasks.

## Revision: app playbooks and smaller questions (2026-11-29, second live run)

Goal: keep a small open model (Kev 0.8B, phone-sized) and give it only small, concrete questions.

- **Playbooks** (`Agent/Playbooks.swift`) know the usual path for common tasks and are asked before the general menu.
  Each returns a code step (no model), a narrowed choice (at most 4 items), or "done".
  - `OpenAppPlaybook`: "open settings" → open the app; done when it is in front.
  - `PlayMediaPlaybook` (Spotify, YouTube, Apple Music): search link → the model picks among at most 4 results
    that share words with the request → tap Play/Shuffle → done when a Pause button or "Now playing" shows.
- **A playbook decides "done"** for its task, after each step and after a recipe replay. A model "complete" is ignored
  while the playbook still has a step; when the playbook sees the task done, no model check is needed.
- **Agreement on narrowed lists**: when `none_here` wins by under 0.1, the model's best item is taken, because every
  item in a playbook's list is already code-approved.
- **General menu**: at most 5 items plus "done".
- **Verify** is one yes/no question ("Is the whole request now done on this screen?"); progress vs no effect is the
  screen comparison.

Live result (Kev 0.8B on the Mac, simulated phone): "play telugu songs on spotify" plays in 0.4 s with 2 small model
questions; the second run replays the recipe with no model call (0.0 s). The simulator only models Spotify, so
other apps are not tested yet.

## Revision: recovery ladder and the simulator benchmark (2026-11-29)

- **Ownership**: a playbook declares the requests it owns (`owns`). For an owned task only the playbook decides "done"
  (no model verify), and when it has no step for a screen, the recovery ladder runs instead of the general menu.
- **Recovery ladder** (`Agent/Recovery.swift`), all code, also used after any no-effect step:
  1. close a pop-up: buttons labelled not now / no thanks / maybe later / later / skip / close / dismiss
     ("Cancel" is excluded: in search bars it clears the search);
  2. scroll down; 3. go back one screen; 4. reopen the app at its start screen; then stop with a clear reason.
  At most 4 recovery steps per task. Whether a rung helped shows in the next decide. Pop-up taps never go into recipes.
- **Agreement rule, tiered**: on a playbook's list, `none_here` yields to the model's best item when it leads by under
  0.1, or under 0.2 when code also ranked that item first (two signals agree).
- **Benchmark**: `KEV_URL=… swift run computah-sim --bench` runs scenarios on a simulated phone (Spotify playlist and
  artist pages, a "Try Premium" pop-up, a Play button below the fold, YouTube, Settings) and a recipe replay check.
  Kev 0.8B result: **7/7** (each task 0.0–0.3 s, at most 2 model calls; the replay needs only the classifier call).
  The "two steps" scenario was for the sub-goal step (see below).

## Revision: sub-goals (2026-11-29)

- **Splitter** (`Pipeline/Subgoals.swift`), code only: a request splits at "and", "then", "and then", a comma or a
  semicolon, only when the next part starts with an action verb and both parts have at least two words
  ("open settings and then play lofi beats on youtube" → 2 parts; "play rock and roll on spotify" stays whole).
- **Each part runs the whole flow** in order: its own classification, review, recipe lookup and save, loop and
  recovery. Recipes are saved per part, so parts are reused across different combined requests.
- **No false "Done"**: the pipeline reports "Done" only when every part finished. A part that stops ends the run with
  "I did “…”, but I stopped at “…”. <reason>".
- Event `subgoal("2/2: …")`; telemetry path joins parts ("kev > cache").
- Benchmark: Kev 0.8B **9/9**, including "open settings and then play lofi beats on youtube" and
  "play telugu songs on spotify, then open settings".
- Not yet: a scratchpad that carries results between parts ("copy this and add it to notes").

## Revision: clarifying questions (2026-11-29)

- **Clarifier** (`Pipeline/Clarification.swift`), code only, before each part:
  - media request with no app named and no media app in front → "Which app should I use: Spotify, YouTube or Apple
    Music?" Safe guess with no answer: YouTube for "watch", else Spotify.
  - media request with nothing to play ("play on spotify", "play some music") → "What should I play?" No safe guess.
  - The screen is read only when the words show a question may be needed.
- **One question per request**, across all parts. A second missing detail uses its safe guess, or stops.
- **No answer**: use the safe guess and say so in the result ("… (nobody answered, so I used Spotify)"), or stop with
  the question when there is no safe guess. Nothing is tapped before a required answer.
- **Asking** (`Asker`): Hands speaks the question and shows it in the app (`AgentStatus.pendingQuestion`). The user's
  next command ("Hey Siri, ask Tappy …" or typed) is the answer, not a new task. It times out like a confirmation.
- **Parser fix**: an app name after "on/in/using/with/via/open/launch" wins ("play some music on youtube" → YouTube).
- Event `asking(question)`. Benchmark with simulated answers: Kev 0.8B **13/13**.

## Revision: lessons from failures (2026-11-29)

- **Lesson store** (`Pipeline/Lessons.swift`), local only (App Group `lessons.json`), no model and no training:
  - a tap that changed nothing → `noEffect` (penalty 10 each);
  - a tap followed by "go back" → `deadEnd` (penalty 25 each); penalty capped at 60, keyed per app and tap;
  - only element taps are remembered (not scrolls, not pop-up taps);
  - the taps of a finished task are forgiven.
- **Applied to every menu** (general and playbook lists) before the model sees it: failed taps move down, and taps with
  penalty ≥ 25 drop out while other items remain. The agreement rule's "code top" is the ranked top.
- **Recipes skip detours**: a "go back" after a dead-end tap removes that tap (and scrolls before it) from the trace.
- Benchmark: "dead end, first time" (the preferred result opens an unavailable page) recovers in 6 steps; "dead end,
  learned" (same task, no recipe, same lessons) takes 3. Kev 0.8B: **15/15**, stable over two runs.

## Revision: a local 4B planner for open-ended requests (2026-11-29)

Tappy was "a classifier on deterministic code". To make it agentic while staying open source and small:

- **Planner** (`Pipeline/Planner.swift`): a generative open model, **Qwen3.5-4B** 4-bit MLX (Apache 2.0, 3.0 GB),
  served locally by `mlx_lm.server` (OpenAI-compatible) from Kev's Python environment on port 8011.
- **Plans are Tappy commands** ("play instrumental focus music on Spotify", "search the web for trains from …"),
  never taps. Each step runs through the normal executor: playbooks, menu + Kev 0.8B, recovery, lessons.
- **Router**: playbook-owned or clarifiable requests skip the planner (fast path unchanged). Open-ended requests
  (plan/find/something/bored/…, or 7+ words) go to the planner.
- **Replanning**: a failed step sends the planner what was done and why it failed; it writes the remaining steps
  (max 2 replans). "ask the user to confirm …" ends the run before anything risky. Planner down → direct run.
- **Prompt**: rules (music → one "play … on Spotify" step; info → "search the web for …"; never pay/book/send) plus
  four examples. Plans take 0.6–1.6 s on an M5.
- **Web-search playbook**: "search the web for X" opens the search and is done when a browser shows it; web searches
  are always classified safe (read-only).
- **Splitter**: splits only between two actions ("I'm bored, put on …" stays whole for the planner).
- Benchmark with planner: **18/18** (adds "mood to music", "vague artist ask", "trip, stop to ask"). Without the
  planner those three end in a false "Done" after a pointless web search.
- Next: log planner traces (goal → plan → results) as training data for a Tappy adapter, so the phone-sized model
  learns to plan common tasks itself.

## Planner size comparison (2026-11-29, M5 16 GB, same prompt)

| Planner (4-bit MLX, Apache 2.0) | Download | Plan time | 7 planning goals | Benchmark (with execution) |
|---|---|---|---|---|
| Qwen3.5-4B | 3.0 GB | 0.6–3.3 s | 7/7 | 18/18 |
| Qwen3.5-2B | 1.7 GB | 0.4–3.0 s | 5/7 (mood → web search; sloppy trip) | 17/18 |
| Qwen3.5-0.8B | 0.6 GB | 0.2–2.1 s | 5/7 ("focus" → only "open Spotify"; trip without confirm) | 17/18 |

Decision: keep the 4B planner on the Mac now. For phones, distill: fine-tune Qwen3.5-0.8B (the same base family as
Kev 0.8B) on the 4B's successful plans from the trace log (`planner-sft.jsonl`, filter by planner name), then compare
again on this table. `mlx_lm` (already in Kev's environment) can train a LoRA on the Mac.

## Events

New `AgentEvent` cases: `classified(String)`, `replaying(String)`, `fellBack(String)`, `retrying(Int)`. The app's event list shows them.

## Wiring

- New protocol `AgentRunner`. `AgentLoop` and `TaskPipeline` both conform.
- `AgentService.LoopFactory` returns `any AgentRunner`.
- `HandsRunner` builds a `TaskPipeline` with a `FileRecipeStore` and a `TelemetryQueue` in the App Group container.

## Tests

- Classifier: rules, Kev raise, Kev cannot lower, low confidence, Kev failure.
- Recipe: template building, matching with slots, quotes, no match.
- Replayer: full replay, divergence, confirmation on risky taps.
- Pipeline: cache hit with no loop model calls, miss → save recipe, one-off is never cached, plan declined touches nothing, 3 failed tries → capability message, divergence → Kev continues.
- Telemetry: records hold no request text or labels; keys match the table columns; the Supabase preset uses the right URL and headers; uploader sends and clears; 409 and 400 never block the queue; other errors keep the rows.

## Not in scope

- Running `supabase/telemetry.sql` on the Supabase project (the user does this once).
- The on-device Kev MLX port.
- Building the Hands and App targets in Xcode (needs `xcode-select` set to Xcode).
