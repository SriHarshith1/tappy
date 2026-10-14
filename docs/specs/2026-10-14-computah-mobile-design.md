# Computah Mobile — design

Status: v1 design, decided on defaults (user set a `/goal` to build; recommended option A+thin system actions taken).
Reference: [musubipapi/computah](https://github.com/musubipapi/computah) (MIT) — macOS voice agent driven by TypeSafe Jev.

## Intent

- **Said:** bring Computah to the phone. Siri's scope is narrow. Use Jev (fast), browser use, existing Apple
  architecture, and local/on-device models where possible.
- **Assumed:** iPhone, native Swift, iOS 26+. Goal is a voice agent that finishes multi-step tasks Siri cannot.
- **Success for v1:** speak "find the cheapest flight to Lisbon next Friday on google flights" and watch the in-app
  browser carry it out step by step, with every step verified and risky steps confirmed.

## The iOS constraint

macOS Computah drives *any* app through the Accessibility tree. iOS forbids one app from reading or driving another.
Computah Mobile therefore acts through three surfaces, in priority order:

| Surface | What it controls | Why |
| --- | --- | --- |
| **Browser** (in-app `WKWebView`) | Any website: read DOM, click, type, scroll, navigate | Only place on iOS with full, Mac-like control |
| **System capabilities** | Open URL/app scheme, run a Shortcut, compose SMS/mail, create reminder/event | Covers what Siri does, but chained by the agent |
| **Siri entry** (App Intents) | "Hey Siri, ask Computah …", Action Button, Shortcuts | Uses Siri as the trigger, Computah as the brain |

## Architecture

```
Voice (SpeechAnalyzer, on-device) ──► transcript
Siri / Action Button (App Intent) ──► transcript
Typed command ──────────────────────► transcript
                                        │
                                        ▼
                              AgentLoop (ComputahMobileCore)
   observe ─► PageSnapshot / capability catalog
   decide  ─► ChoiceModel  (Jev primary, Apple Foundation Models fallback)
   check   ─► code validates IDs, value spans, safety policy
   act     ─► BrowserDriver (WKWebView JS bridge) | SystemCapability
   verify  ─► re-observe + ChoiceModel "outcome" judgment
   loop until done / stopped / step budget
```

### Units

- **ComputahMobileCore** (Foundation only, unit-tested on macOS)
  - `Jev/` — wire types, `ChoiceModel` protocol, `JevClient` (HTTP, option-budget splitting with finalist round),
    `FallbackChoiceModel` (primary → fallback on transport failure).
  - `Browser/` — `PageElement`, `PageSnapshot`, `BrowserAction`, `BrowserDriver` protocol, `SnapshotScript` (JS that
    tags interactive elements with `data-computah-id` and returns JSON).
  - `System/` — `SystemCapability` protocol + `CapabilityRegistry`.
  - `Agent/` — `SourceTokens` (UTF-16 spans, like upstream), `SafetyPolicy`, `AgentLoop`, `AgentEvent`.
- **ComputahMobileKit** (Apple frameworks; compiles on macOS SDK, UIKit parts gated `#if os(iOS)`)
  - `WebViewDriver` — `BrowserDriver` over `WKWebView.callAsyncJavaScript`.
  - `LocalChoiceModel` — `ChoiceModel` over `FoundationModels` (`LanguageModelSession` + `@Generable`).
  - `VoiceInput` — on-device `SpeechAnalyzer`/`SpeechTranscriber`.
  - `SystemCapabilities` — open URL, run Shortcut (`shortcuts://run-shortcut`), SMS/mail via URL, reminder via EventKit.
  - `KeyStore` — Keychain for the TypeSafe key.
  - `AskComputahIntent` + `ComputahShortcuts` — Siri/Shortcuts/Action Button entry.
- **App/** — SwiftUI shell (`ComputahMobileApp`, `AgentView`), `project.yml` for XcodeGen.

## Decision protocol (per step)

One Jev request with independent questions sharing state:

- `route`: `browser_action` | `navigate` | `system` | `done`
- `action`: one of the snapshot's element choices (`e12_click`, `e7_type`, …) + `scroll_down`, `scroll_up`, `back`
- `capability`: one of the registry's capability IDs
- `value_start` / `value_end`: source token IDs bounding typed text or URL (code extracts the original text; the model never rewrites it)

After acting, a second request asks `outcome`: `complete` | `progress` | `no_effect`.
`none_here` on any required question stops the loop with "not sure" rather than guessing.

## Safety

- Never type into `password` fields; never transmit their values in snapshots.
- Clicks on elements whose label/role match submit-payment / buy / send / delete, and every system capability marked
  `.confirm`, require `ConfirmationGate` approval.
- A new utterance cancels the running task (no input is sent after cancel).
- Step budget (default 12) and `no_effect` twice in a row → stop.
- Uncertain actions are never repeated blind (upstream rule).

## Testing

- Core: Swift Testing with a scripted fake `ChoiceModel` and fake `BrowserDriver` — routing, value extraction,
  safety gating, budget/stop conditions, Jev wire encoding/decoding, option splitting.
- Kit: compile check against the macOS SDK (`swift build`). iOS UI requires Xcode — not verifiable on this machine.

## Out of scope for v1

Conversation relationship (replace/revise/append), multi-tab browsing, background execution, Deepgram streaming.
