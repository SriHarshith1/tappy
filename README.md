# Tappy

Control your iPhone with your voice, beyond what Siri can do.

Say "Hey Siri, ask Tappy", then "play Telugu songs on Spotify". Tappy reads what is on screen, a decision model
picks the next tap, Tappy makes it and checks the result, step by step, until the song plays.

> **Inspired by [Computah](https://github.com/musubipapi/computah).** Tappy is a side project that started from
> Computah for Mac. Computah showed that a small "System One" choice model can drive real apps one step at a time.
> Tappy takes that idea to the iPhone (and back to the Mac), and adds voice, a task pipeline, playbooks and a planner.
> All credit for the original idea goes to the Computah project.

The decision model is Jared Palmer's open
**[Kev 0.8B](https://github.com/jaredpalmer/kev)** (`jaredpalmer/kev-0.8b`, served from your Mac), with Apple's
on-device model as an offline fallback. TypeSafe's hosted Jev still works as an option.

**This is an experiment for personal use.** It drives apps through Xcode's UI-testing system, so it needs Developer
Mode and your own Apple signing, and it cannot be distributed on the App Store. The model can choose the wrong action.
Taps that buy, send, delete, book or call wait for your "yes". So does Return
outside a search box, and a tap on a control with no name.

## How it works

```mermaid
flowchart LR
    S["Hey Siri, ask Tappy"] --> I["App Intent"]
    M["Tappy app<br/>mic or typing"] --> C
    I --> C["HandsClient"]
    C -- "localhost:8100 + token" --> H
    subgraph H["Hands (UI-test runner on the iPhone)"]
        O["observe<br/>read screen tree"] --> D["decide<br/>Kev 0.8B / Apple FM"]
        D --> K["check<br/>IDs, safety"] --> A["act<br/>tap, type, swipe, deep link"]
        A --> V["verify<br/>read again"] -- "more to do" --> O
    end
    A --> APP["Spotify, WhatsApp, Settings…"]
```

Every step, Tappy turns the screen into a numbered list of choices (`e7_tap: Tap the cell "Top Telugu Hits"`) and
asks the model to pick one. The model never writes free text or coordinates; code maps its answer back to a real
element. Text to type is cut from your own words by token position.

Architecture diagram and walk-through: [docs/specs/2026-10-14-computah-mobile-design.md](docs/specs/2026-10-14-computah-mobile-design.md).

### Task pipeline

The loop above runs inside a pipeline (`Sources/ComputahMobileCore/Pipeline`):

1. **Classify**: word rules, then Kev, sort each request as one-off, safe or needs review. Rules always win on risk.
2. **Review**: for a needs-review task, you approve the plan before anything is touched.
3. **Recipe cache**: a task that worked is saved as a recipe with slots (`play {s0} on spotify`). The next matching request
   replays it with no model call. Risky taps still ask you. If the screen changes, Kev continues from that step.
4. **Kev loop**: at most 3 tries, each from the current screen. Then: "That is not in my current capabilities yet."
5. **Telemetry**: anonymous step shapes and outcomes go to a local queue. They are uploaded to the Supabase table
   `telemetry_runs` only when `COMPUTAH_SUPABASE_URL` and `COMPUTAH_SUPABASE_PUBLISHABLE_KEY` are set in `.env`.
   No request text, typed text or screen labels. Run [supabase/telemetry.sql](supabase/telemetry.sql) once in the
   Supabase SQL editor first.

Spec: [docs/specs/2026-11-29-task-pipeline-design.md](docs/specs/2026-11-29-task-pipeline-design.md).

## Layout

The app was first called Computah Mobile. The code modules (`ComputahMobileCore`, `ComputahMobileKit`) and the
`COMPUTAH_*` settings keep that first name.

| Path | What |
| --- | --- |
| `Sources/ComputahMobileCore` | Agent loop, System One client (Jev/Kev), safety, Hands API. Foundation only. |
| `Sources/ComputahMobileKit` | Apple glue: loopback server, on-device speech, Apple Foundation Models, Keychain, speech output |
| `Hands/` | The XCUITest runner that reads and drives apps |
| `App/` | SwiftUI app and Siri phrases |
| `Tests/` | `swift test` suite |
| `project.yml` | XcodeGen project for the app and Hands |
| `Mac/` | Tappy for the Mac: menu-bar app, Whisper voice input, Accessibility "Hands" for Mac apps |

## Tappy for the Mac

A lean menu-bar app (the `.dmg` is about 2 MB). Talk with the menu button or **⌥Space**; open-source speech to text
turns it into text; Tappy's pipeline then works on the app you were using, through the macOS Accessibility API.

```bash
scripts/make-dmg.sh          # → build/Tappy.dmg
```

First run, from the menu-bar panel's Setup list:

1. **Accessibility**: Allow, then turn Tappy on in System Settings › Privacy & Security › Accessibility.
2. **Speech**: Download Whisper small.en (218 MB, once, into `~/Library/Application Support/Tappy/models`).
3. **Decision model**: Start Kev (runs Kev 0.8B offline from `~/.cache/computah/kev`, set up by `scripts/serve-kev.sh`).

Test modes: `Tappy --transcribe clip.wav` (speech to text) and `Tappy --dump [bundle-id]` (what Tappy reads in an app).

Open source only: speech is [OpenAI Whisper](https://github.com/openai/whisper) small.en (MIT) through
[WhisperKit](https://github.com/argmaxinc/argmax-oss-swift) (MIT) on the Neural Engine; decisions are
[Kev 0.8B](https://github.com/jaredpalmer/kev) (Apache 2.0). Nothing leaves the Mac. Recipes, lessons and the telemetry
queue live in `~/Library/Application Support/Tappy`.

## Planner and distillation

Open-ended requests ("find something relaxing to study with", "plan my trip …") go to a local planner,
**Qwen3.5-4B** (4-bit MLX, Apache 2.0), served by `mlx_lm.server` on port 8011 (the Mac app's **Start planner**).
It writes Tappy commands; the executor runs them and asks it to replan when a step fails.

To make a phone-sized planner, distill the 4B into **Qwen3.5-0.8B**:

1. `python3 scripts/planner-goals.py` → varied training goals and held-out goals.
2. With the 4B running: `PLANNER_URL=http://127.0.0.1:8011 swift run -c release computah-sim --plan-file build/planner-data/goals-train.jsonl --out build/planner-data/teacher-train.jsonl`
   (and the same for `goals-eval`).
3. `python3 scripts/planner-dataset.py build/planner-data/teacher-train.jsonl` → checked LoRA data.
4. Train in Google Colab (T4): open `training/planner-distill-colab.ipynb`, upload `build/planner-data/colab/tappy-planner-data.zip`.
5. `scripts/import-planner.sh ~/Downloads/tappy-planner-0.8b.zip` → 4-bit MLX model, then serve and benchmark it.

Training on a 16 GB Mac works with `mlx_lm.lora` but makes the laptop slow for over an hour, so Colab is the default.

## Setup

You need a Mac with Xcode 26+, an iPhone on iOS 26+, and an Apple ID.

1. `brew install xcodegen && xcodegen`, then open `Tappy.xcodeproj`.
2. In `project.yml` set `bundleIdPrefix` and `DEVELOPMENT_TEAM`, and rename `group.tappy.mobile` to an App Group
   you own (also in `Sources/ComputahMobileKit/Pairing.swift`). Run `xcodegen` again.
3. On the iPhone: Settings → Privacy & Security → Developer Mode → On.
4. Run the **Tappy** scheme on the phone once to install the app.
5. Serve the decision model, Kev 0.8B:
   - Run `scripts/serve-kev.sh` on your Mac. It serves `jaredpalmer/kev-0.8b` (any Apple Silicon Mac; validated
     context 8,192 tokens). `MODEL=jaredpalmer/kev-4b` picks a larger Kev.
   - `cp .env.example .env` and set `KEV_URL=http://<mac-ip>:8009`.
   - Optional instead: hosted Jev with `TYPESAFE_API_KEY` and `COMPUTAH_MODEL=jev`.
6. `scripts/start-hands.sh`. When the phone says "Hands is ready" you can unplug it.
7. Open Tappy once so it pairs, choose the model in Settings, then try "Hey Siri, ask Tappy".

After a phone restart, run `scripts/start-hands.sh` again.

## Siri phrases

| Say | Does |
| --- | --- |
| "Ask Tappy" | Siri asks "What should I do?", then Tappy does it |
| "Tappy yes" | Approves the action Tappy asked about |
| "Tappy stop" | Cancels the current task |

## Development

```bash
swift build        # Core and Kit (macOS SDK)
swift test         # 112 tests with fake screens and models
```

The Hands and App targets build only in Xcode for an iOS device.

## Yet to do

The order is Mac first, then the iOS Simulator, then a real iPhone.

**Mac**
- [ ] Verify the YouTube video pick in a browser (the search works, the result tap is not tested yet).
- [ ] Verify the Spotify desktop app (Electron web content) end to end.
- [ ] More playbooks for common Mac apps (Messages, Notes, Calendar).

**iPhone**
- [ ] Generate the Xcode project (`project.yml`) and build the Hands and App targets.
- [ ] Run the benchmark tasks in the iOS Simulator.
- [ ] Test on a real iPhone with "Hey Siri, ask Tappy".
- [ ] Run Kev on the phone itself (a Swift port of Kev's MLX model code).

**Models**
- [ ] Run the Colab notebook (`training/planner-distill-colab.ipynb`) to distill the 4B planner into 0.8B.
- [ ] Import the result with `scripts/import-planner.sh` and compare it with the 4B on the benchmark.
- [ ] Train a Tappy adapter for Kev 0.8B from the exported decision traces.

**Agent**
- [ ] A scratchpad that carries results from one sub-goal to the next ("find X, then save it to Notes").
- [ ] Task templates for multi-step tasks that need review (bookings, payments).

## Limits

- Apps that hide their controls from accessibility (some games, canvas-drawn UIs) cannot be driven.
- Only apps in `Catalog.standard` can be opened by name; extend the list for yours.
- Kev on the phone itself is future work: it needs a Swift port of Kev's MLX model code.

## License

MIT
