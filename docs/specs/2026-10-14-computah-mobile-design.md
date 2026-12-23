# Computah Mobile — design

Status: v1, revised 2026-10-14 after user direction ("not a browser agent: Hey Siri, open Spotify, play Telugu songs";
decision model Jev or Kev).
Reference: [musubipapi/computah](https://github.com/musubipapi/computah) (MIT), the macOS original.
Decision models: TypeSafe Jev (hosted) and [Kev](https://github.com/jaredpalmer/kev) (Apache-2.0, same System One API).

## Intent

- **Said:** Siri only does what apps registered with it. Build Computah for the phone: it should operate apps the way a
  person does, with a decision model (Jev, or a small Kev) choosing each step.
- **Assumed:** iPhone, iOS 26+, personal use (sideloaded with the user's own signing).
- **Success for v1:** "Hey Siri, ask Computah" → "play Telugu songs on Spotify" → Spotify is playing a Telugu playlist,
  with each step verified and risky taps confirmed.

## The iOS constraint, and the answer

An App Store app cannot read or tap other apps. XCUITest can: a UI-test runner may drive any app on the device. This is
how WebDriverAgent and Appium work. Computah Mobile runs its agent inside such a runner, called **Hands**.

Consequences, accepted for v1:
- Developer Mode on, the user's own signing (free: re-sign every 7 days; paid: yearly). Not App Store distributable.
- A Mac starts Hands after each phone restart (`scripts/start-hands.sh`). It then runs untethered.
- The agent loop must live in Hands, not in the app. iOS suspends a backgrounded app within seconds, and the app is
  always in the background while Hands drives another app.

## Architecture

```
"Hey Siri, ask Computah" ─► AskComputahIntent (App Intents, no app launch)
Computah app (mic via SpeechAnalyzer, or typed) ─┐
                                                 ├─► HandsClient ── HTTP 127.0.0.1:8100 + pairing token ─► Hands
                                                 ┘
Hands (XCUITest runner, stays alive)
  HandsServer (Network, loopback only) → HandsRouter → AgentService (one task at a time)
  AgentLoop: observe → decide → check → act → verify
     observe: XCUIScreenDriver reads the foreground app's accessibility tree → ScreenSnapshot
     decide:  ChoiceModel = SystemOneClient(Jev | Kev) with LocalChoiceModel (Apple FM) fallback
     act:     tap / type / swipe / edge-back / open app / open deep link (XCUIDevice.system.open)
  Speaker: speaks results and confirmation questions
```

### Units

| Unit | Where | Purpose |
| --- | --- | --- |
| `SystemOneClient` | Core | System One wire format, option splitting with finalist round; `.jev` / `.kev` presets |
| `FallbackChoiceModel` | Core | Primary model, on-device model when the primary fails to answer |
| `ScreenSnapshot`, `ScreenAction`, `ScreenDriver` | Core | What Hands sees and can do |
| `Catalog` | Core | Curated apps (iOS cannot list installed apps) and deep-link templates (`spotify:search:{q}`, …) |
| `SourceTokens` | Core | UTF-16 token spans: the model selects tokens, code extracts the original text |
| `SafetyPolicy`, `ConfirmationGate` | Core | Secure fields never offered; risky taps and Shortcuts need a yes |
| `AgentLoop` | Core | The bounded loop |
| `AgentService`, `HandsRouter`, `HTTPMessage`, `HandsClient` | Core | Hands' localhost API, cancellation, confirmations |
| `HandsServer`, `Pairing`, `Speaker`, `ModelFactory`, `SettingsStore`, `KeyStore` | Kit | Apple-framework glue |
| `LocalChoiceModel` | Kit | Apple Foundation Models, constrained by a dynamic enum schema to the offered IDs |
| `VoiceInput` | Kit | On-device `SpeechAnalyzer` |
| `XCUIScreenDriver`, `HandsRunner` | Hands/ (Xcode) | XCUITest bindings and the never-ending test |
| `ComputahApp`, intents | App/ (Xcode) | SwiftUI shell; Ask / Yes / Stop Siri phrases |

## Decision protocol (per step)

One System One request; independent `choice` questions share state (`original_request`, `source_tokens`,
`verified_progress`, `observed_scene`):

- `route`: `screen_action` | `open_app` | `open_link` | `done`
- `action`: `eN_tap`, `eN_type`, `eN_submit`, `swipe_up`, `swipe_down`, `back`
- `app`: catalog bundle IDs
- `link`: catalog deep-link IDs
- `value_start` / `value_end`: source token IDs bounding text to type or search

After acting: `outcome` = `complete` | `progress` | `no_effect`. `none_here` on a needed answer stops with a spoken
explanation instead of guessing. Kev's validated context is 8,192 tokens, so the Kev preset splits lists at 32 options
and Hands offers at most 64 actions.

## Model options

| Model | Runs | Notes |
| --- | --- | --- |
| Jev | TypeSafe cloud | Default; most accurate |
| Kev-4B (or 0.8B / 9B) | Your Mac via `scripts/serve-kev.sh`, phone calls it over Wi-Fi; or a Modal endpoint | Same API, Apache-2.0, private to your network |
| Apple Foundation Model | On the phone | Offline fallback; no download |
| Kev-0.8B on the phone | Future | Needs a Swift port of Kev's MLX model code (`kev/mlx_model.py`, pointer head over options) |

## Safety

- Secure text fields are never offered and their values never leave Hands.
- Taps whose label contains buy, pay, send, delete, book, call, … and any Shortcut run need confirmation.
  So do Return outside a search box (it sends in chats) and a tap on a control with no words in its label.
  Hands speaks the question; "Hey Siri, Computah yes" approves; 45 s silence declines.
- Localhost API requires the pairing token (any app on the phone can reach localhost). Server binds loopback only.
- A new command cancels the current one; nothing is sent after cancellation.
- Step budget 15; two consecutive `no_effect` steps stop the task. Uncertain input is never repeated blind.

## Testing

- `swift test`: 34 Swift Testing tests over Core with fake model, screen and transport — the Spotify flow, routing,
  value extraction, safety gating, confirmation via the API, cancellation, step limits, wire format, splitting, HTTP framing.
- Kit compiles against the macOS SDK (FoundationModels, Speech, Network, AVFoundation).
- App intents type-check against the macOS SDK. SwiftUI views and the Hands target need Xcode and a device.

## Out of scope for v1

Kev on-device port, conversation follow-ups ("no, the other one"), vision for apps with empty accessibility trees,
Android (AccessibilityService would replace Hands).
