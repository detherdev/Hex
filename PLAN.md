# Hex Fork — Implementation Plan

**Target repo:** fork of `kitlangton/Hex` (macOS voice-to-text, SwiftUI + The Composable Architecture)
**Audience:** Claude Code, executing against a local clone of the fork.

## Goals

1. **Restyle the red on-screen indicator** that appears while recording/transcribing.
2. **Remove the menu bar item** (the Hex hexagon icon the user thinks of as the "mic button").
3. **Display the live transcript on screen** while/after dictating.

Work the phases in order. Phases 1 and 2 are small and low-risk; Phase 3 is the real feature and is tiered — implement Tier A first as a checkpoint, then stop and confirm before attempting B or C.

---

## Ground truth (already verified against the source — do not re-derive)

- The app target is `Hex/`; a separate Swift package `HexCore/` holds pure logic (hotkeys, word remapping). None of the three goals live entirely in `HexCore`.
- **Indicator:** `Hex/Features/Transcription/TranscriptionIndicatorView.swift` renders a red capsule. It is hosted in a screen-covering `Hex/Views/InvisibleWindow.swift` and driven by `TranscriptionView` (defined at the bottom of `Hex/Features/Transcription/TranscriptionFeature.swift`). `TranscriptionView` passes only `status` and `meter` into the indicator.
- **Menu bar:** the visible item is a `MenuBarExtra { … } label: { … }` in `Hex/App/HexApp.swift`. `HexAppDelegate` declares a `statusItem` property but it is **dead code** — do not chase it.
- **Transcription pipeline is one-shot, not streaming.** On hotkey release, `handleStopRecording` in `TranscriptionFeature.swift` records to a file, then calls `transcription.transcribe(url, model, opts) { _ in }` exactly once. The trailing closure is a numeric `Foundation.Progress` (see `transcribe` signature in `Hex/Clients/TranscriptionClient.swift`), **not** partial text. Both backends — WhisperKit and the default Parakeet/FluidAudio — are file-in/string-out. There is no live transcript text available today; Phase 3 must create it.
- **Live audio is reachable.** `Hex/Clients/SuperFastCaptureController.swift` already installs an audio tap (`inputNode.installTap`) with a PCM ring buffer (`append` / `recentSamples`). This is the hook point for real streaming (Tier C) and for chunked transcription (Tier B).
- **Hot reload is already wired.** Views import `Inject` and use `@ObserveInjection` / `.enableInjection()` (InjectionIII). Color/layout tweaks can reload live in the running app without a full rebuild.
- **Build constraints:** Apple Silicon only. Full **Xcode** must be installed (the app target needs `xcodebuild` + code signing; Command Line Tools alone cannot build it). You may edit outside the Xcode IDE and build from the terminal. Set Debug signing to "Apple Development" so microphone/accessibility TCC permissions persist across launches.
- **Changesets:** upstream expects a `.changeset/*.md` per user-facing change (`bun run changeset:add-ai patch "summary"`). Optional for a personal fork; include if you may upstream.

---

## Phase 0 — Baseline

1. Confirm a clean build of the untouched fork before editing anything:
   ```bash
   xcodebuild -scheme Hex -configuration Release
   ```
   (Or open `Hex.xcodeproj` in Xcode and run once to grant mic + accessibility permissions.)
2. Confirm `HexCore` logic tests pass:
   ```bash
   cd HexCore && swift test
   ```
3. Create a working branch. Commit after each phase so every change is isolated and revertible.

**Do not proceed until the baseline app runs and records/pastes normally.**

---

## Phase 1 — Restyle the recording indicator

**File:** `Hex/Features/Transcription/TranscriptionIndicatorView.swift` (only this file).

The recording color is spread across ~8 spots inside this view: `backgroundColor` (`.recording` case), `strokeColor` (`.recording`), `innerShadowColor` (`.recording`), three overlay `RoundedRectangle`s using `Color.red` / `Color.white`, two `.shadow(color: .red…)` modifiers, and `.changeEffect(.glow(color: .red.opacity(0.5)…))`.

**Task:** centralize the color so there is a single knob.

1. Add two constants to the struct:
   ```swift
   let recordingColor: Color = .green        // change to taste
   let recordingNSColor: NSColor = .systemGreen
   ```
2. Replace every recording-state `Color.red` / `.red` with `recordingColor`, and every `mixedNSColor(.red, …)` / `NSColor` red with `recordingNSColor`. Leave the `.transcribing` / `.prewarming` blue states as-is unless the user asks otherwise.
3. Keep the `#Preview` block working (it exercises all five `Status` cases).

**Acceptance:** while recording, the capsule shows the new color with the same pulse/meter animation; transcribing state unchanged; preview renders.

**Notes:** if the user later prefers to *suppress* the capsule during recording (because the live-text view from Phase 3 replaces it), make `TranscriptionView.status` return `.hidden` for the recording case — but keep the `InvisibleWindow`, since Phase 3 renders into it. Don't do this yet; it's a Phase 3 decision.

**Effort: low. Risk: low.**

---

## Phase 2 — Remove the menu bar item

**File:** `Hex/App/HexApp.swift`.

**Trap to handle first:** the `MenuBarExtra` is currently the primary way to open **Settings** and **Quit**. Removing it without another entry point can leave a running, invisible app that can only be quit via Activity Monitor or the "force quit hex" voice command. Decide the escape hatch before deleting.

**Task:**

1. Remove the entire `MenuBarExtra { … } label: { … }` scene from `body`.
2. Preserve a Settings/Quit path. Preferred: keep the **dock icon** so the app menu and ⌘, remain available.
   - Ensure `hexSettings.showDockIcon` is effectively on (see `updateAppMode()` in `HexAppDelegate`, which sets `.regular` vs `.accessory` activation policy).
   - `applicationShouldHandleReopen` already reopens Settings on dock click; the `.commands` block keeps ⌘, working.
   - Alternative: replace the removed scene with a SwiftUI `Settings { AppView(store: HexApp.appStore) }` scene.
3. Do **not** attempt a zero-width `MenuBarExtra` label — SwiftUI still reserves space. Remove the scene outright.
4. Ignore the dead `statusItem` property in `HexAppDelegate`.

**Acceptance:** no icon in the system menu bar; app still records via hotkey; Settings is reachable (dock click or ⌘,); app is quittable through a normal path.

**Effort: low. Risk: medium** (only because of the quit/settings footgun).

---

## Phase 3 — Live transcript on screen

Implement **Tier A first**, commit, and pause for confirmation. Only continue to B or C if the user wants words appearing mid-speech.

Shared plumbing across all tiers:
- Add a text field to `TranscriptionFeature.State`, e.g. `var transcript: String = ""` (and for streaming, optionally `var hypothesis: String = ""`).
- Add an action to update it, e.g. `case transcriptUpdated(String)`.
- Render it in `TranscriptionView` (bottom of `TranscriptionFeature.swift`) as a `Text` / scrolling caption below the indicator, inside the existing `InvisibleWindow`. You will likely widen or restack the indicator to make room.
- Keep paste-on-release behavior; treat the on-screen text as a monitor, not a replacement for pasting, unless the user says otherwise.

### Tier A — final transcript on screen (fastest; ~hours)
- Set `state.transcript` in `handleTranscriptionResult` (the `modifiedResult` is the finished text).
- Render it in `TranscriptionView`.
- Clear it on `.cancel` / `.discard` / next `startRecording`.
- Result: transcript appears after hotkey release. Not mid-speech, but satisfies "see the transcript" with zero pipeline changes.

**Acceptance:** after dictating and releasing, the transcript is visible on screen and still pastes as before.

### Tier B — chunked pseudo-live (medium; ~days)
- During recording, run a cancellable timer effect (every ~1–1.5s) that snapshots accumulated audio and transcribes the partial via the existing file-based `transcribe(url:…)` API, sending `transcriptUpdated(partial)`.
- Source the audio from `SuperFastCaptureController`'s ring buffer (write a rolling temp file, or reuse `recentSamples`).
- Works with the default Parakeet backend; no new dependency.
- Trade-offs: overlapping re-transcription is compute-heavy; text may "wobble" as chunks resolve. Debounce UI updates.

**Acceptance:** text updates roughly once per second while speaking; final result on release matches the current one-shot output.

### Tier C — true streaming (high; ~1–2 weeks)
- Use WhisperKit's `AudioStreamTranscriber` (real-time, emits confirmed + hypothesis segments).
- Feed it live PCM buffers from `SuperFastCaptureController`'s tap; surface `confirmedText` / `hypothesisText` into `State` → overlay.
- **WhisperKit-only.** The default Parakeet/FluidAudio path exposes only file-based `transcribe(url)`. Either force WhisperKit when live mode is enabled, or fall back to Tier B for Parakeet. Decide this explicitly and gate it on a setting.

**Acceptance:** words appear as the user speaks; confirmed vs hypothesis text visually distinguished; paste-on-release still correct.

**Effort: A low, B medium, C high.** Risk rises with tier (latency, model warm-up, backend divergence).

---

## Suggested execution order

1. Phase 0 baseline.
2. Phase 1 (recolor) → commit.
3. Phase 2 (remove menu bar + confirm quit/settings path) → commit.
4. Phase 3 Tier A → commit → **pause for user confirmation** before B/C.

## Decisions to surface to the user early
- Phase 2: which quit/settings escape hatch (dock icon vs `Settings` scene)?
- Phase 1: exact replacement color, or full restyle/suppress?
- Phase 3: how "live" — final-on-screen (A), ~1s chunks (B), or true streaming (C)? If C, is forcing WhisperKit acceptable?

## Verification checklist (run after each phase)
- App builds: `xcodebuild -scheme Hex -configuration Release`.
- `HexCore` tests pass: `cd HexCore && swift test`.
- Record → transcribe → paste still works end to end.
- Permissions still granted (mic + accessibility) — if re-prompted every launch, fix Debug signing to "Apple Development".
