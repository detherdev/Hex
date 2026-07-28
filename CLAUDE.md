# xWhisper – Dev Notes for Agents

This file provides guidance for coding agents working in this repo. `AGENTS.md` is a symlink to
this file, so edit it once here.

## Project Overview

xWhisper is a macOS application for on‑device voice‑to‑text, forked from
[kitlangton/Hex](https://github.com/kitlangton/Hex). Users activate transcription with hotkeys;
text can be auto‑pasted into the active app.

It supports three model families:

- **Parakeet TDT** (Core ML via FluidAudio) — default, batch decode of the finished recording
- **Whisper** (Core ML via WhisperKit) — batch decode
- **Nemotron streaming** (Core ML via FluidAudio) — decodes *while* the user speaks and drives the
  live transcript in the notch; its finalized text is what gets pasted

Fork‑specific behavior beyond upstream Hex: notch‑attached indicator with a recording timer and a
waveform/live‑text toggle, optional Gemini prompt structuring, paste transforms
(lowercase / strip punctuation), and per‑entry latency in history. The Xcode target and scheme are
still `Hex`; only the product name is `xWhisper` (bundle id `com.detherdev.Hex`).

## Build & Development Commands

The repo is developed against an Xcode beta, and `xcode-select` may point at CommandLineTools —
always set `DEVELOPER_DIR` explicitly. The skip flags are required (swift-syntax macros).

```bash
# Build the app
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer \
xcodebuild build -scheme Hex -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  -skipPackagePluginValidation -skipMacroValidation \
  CODE_SIGNING_ALLOWED=NO

# Run unit tests (from the HexCore package)
cd HexCore && xcrun swift test

# Package a signed drag-to-Applications DMG (Release)
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer ./scripts/make-dmg.sh

# Open in Xcode (recommended for development)
open Hex.xcodeproj
```

> Under current Xcode betas the **swift-testing runner segfaults (signal 11)** while the XCTest
> suites pass. This is pre-existing and unrelated to app code — use
> `xcrun swift test --filter <SuiteName>` to get real results.

## Architecture

The app uses **The Composable Architecture (TCA)** for state management. Key architectural components:

### Features (TCA Reducers)
- `AppFeature`: Root feature coordinating the app lifecycle
- `TranscriptionFeature`: Core recording and transcription logic
- `SettingsFeature`: User preferences and configuration
- `HistoryFeature`: Transcription history management

### Dependency Clients
- `TranscriptionClient`: routes a model name to WhisperKit, `ParakeetClient`, or `NemotronClient`
- `ParakeetClient`: FluidAudio batch ASR (Parakeet TDT v2/v3)
- `NemotronClient`: FluidAudio streaming ASR, wrapping both `StreamingNemotronAsrManager` (English)
  and `StreamingNemotronMultilingualAsrManager` (3.5) behind one interface
- `RecordingClient`: audio capture; also publishes live 16 kHz mono buffers for streaming models
- `GeminiClient`: optional prompt structuring of the finished transcript
- `PasteboardClient`: Clipboard operations
- `KeyEventMonitorClient`: Global hotkey monitoring via Sauce framework

### Key Dependencies
- **WhisperKit**: Core ML transcription (tracking main branch)
- **FluidAudio (Parakeet + Nemotron)**: Core ML ASR. **Pinned by revision**, not branch or tag —
  Nemotron streaming and the multilingual tokenizer repair are newer than the latest tag. Bumping
  it has broken `ParakeetClient` before (`AsrManager.initialize(models:)` removed in favor of
  `init(config:models:)`; `transcribe(url)` now needs `decoderState: inout TdtDecoderState`).
- **Sauce**: Keyboard event monitoring
- **Sparkle**: Auto-updates (feed: https://hex-updates.s3.amazonaws.com/appcast.xml)
- **Swift Composable Architecture**: State management
- **Inject** Hot Reloading for SwiftUI

## Important Implementation Details

1. **Hotkey Recording Modes**: The app supports both press-and-hold and double-tap recording modes, implemented in `HotKeyProcessor.swift`. See `docs/hotkey-semantics.md` for detailed behavior specifications including:
   - **Modifier-only hotkeys** (e.g., Option) use a **0.3s threshold** to prevent accidental triggers from OS shortcuts
   - **Regular hotkeys** (e.g., Cmd+A) use user's `minimumKeyTime` setting (default 0.2s)
   - Mouse clicks and extra modifiers are discarded within threshold, ignored after
   - Only ESC cancels recordings after the threshold

2. **Model Management**: Models are managed by `ModelDownloadFeature`. Curated defaults live in `Hex/Resources/Data/models.json`. The Settings UI shows a compact opinionated list (Parakeet + Nemotron featured, Whisper behind "Show more"). No dropdowns.

3. **Sound Effects**: Audio feedback is provided via `SoundEffect.swift` using files in `Resources/Audio/`

4. **Window Management**: Uses an `InvisibleWindow` for the transcription indicator overlay

5. **Permissions**: Requires audio input and automation entitlements (see `Hex.entitlements`)

6. **Logging**: All diagnostics should use the unified logging helper `HexLog` (`HexCore/Sources/HexCore/Logging.swift`). Pick an existing category (e.g., `.transcription`, `.recording`, `.settings`) or add a new case so Console predicates stay consistent. Avoid `print` and prefer privacy annotations (`, privacy: .private`) for anything potentially sensitive like transcript text or file paths.

## Models (2026‑07)

Curated list lives in `Hex/Resources/Data/models.json`; identifiers are defined by
`ParakeetModel` / `NemotronModel` in HexCore and by WhisperKit variant names.

- Default: Parakeet TDT v3 (multilingual) via FluidAudio
- Parakeet TDT v2 (English)
- **Nemotron Streaming EN 0.6B** (`nemotron-streaming-en-0.6b`, ~630MB, English)
- **Nemotron 3.5 Streaming** (`nemotron-3.5-streaming-multilingual-0.6b`, ~660MB, ~40 locales)
- Whisper Tiny / Base / Large v3 Turbo / Large v3
- Note: Distil‑Whisper is English‑only and not shown by default

**`internalName` strings are persisted in `HexSettings.selectedModel`** — changing one silently
deselects a user's model on upgrade. Display names are UI-only and safe to change.

### Streaming models (Nemotron)

Unlike Parakeet/Whisper, these consume audio *during* the recording:

- `SuperFastCaptureController` already converts its tap to **16 kHz mono** — exactly Nemotron's
  input format — so buffers go to a per-session `AsyncStream<AVAudioPCMBuffer>` sink. Do **not**
  open a second capture engine for streaming ASR; that cost is why an earlier WhisperKit live
  preview was abandoned.
- The sink is attached in `RecordingClient.startRecording()` (so no opening audio is lost
  regardless of effect ordering) and finished on stop (so the consumer drains before finalizing
  instead of racing the last chunk).
- The **1120 ms chunk tier** is used for both variants: 560 ms degrades punctuation over long
  sessions ([FluidAudio#687](https://github.com/FluidInference/FluidAudio/issues/687)), larger
  tiers add visible latency.
- `StreamingNemotronAsrManager.process()` returns `""` — partial text arrives only via
  `setPartialCallback`.
- The multilingual repo ships a `latin/` (pruned vocab) and a `multilingual/` (full vocab) build.
  We always fetch the full-vocab build (`languageCode: "auto"`) so one download covers every
  locale, then apply the user's language via `setLanguage()` prompt conditioning.
- The `AVAudioRecorder` fallback backend publishes no buffers, so `NemotronClient.transcribeFile()`
  replays the finished recording through the same pipeline — a Nemotron selection must never paste
  nothing.

### Storage Locations

- WhisperKit models
  - `~/Library/Application Support/com.kitlangton.Hex/models/argmaxinc/whisperkit-coreml/<model>`
- Parakeet / Nemotron (FluidAudio) — under the app container's Application Support:
  - `…/Application Support/FluidAudio/Models/parakeet-tdt-0.6b-v3-coreml`
  - `…/Application Support/FluidAudio/Models/nemotron-streaming/1120ms`
  - `…/Application Support/FluidAudio/Models/nemotron-multilingual/multilingual/1120ms`
  - We set `XDG_CACHE_HOME` on launch so these stay inside the container. Legacy
    `~/.cache/fluidaudio/Models/…` is not visible to the sandbox; re‑download or import.
  - Release and Debug use different bundle ids, so each has its **own** model cache.

### Progress + Availability

- WhisperKit: native progress
- Parakeet: best‑effort progress by polling the model directory size during download
- Nemotron: FluidAudio's `DownloadUtils.ProgressHandler`, mapped onto 0–95% with the tail reserved
  for load; availability is a `metadata.json` check in the variant directory
- Availability detection scans both `Application Support/FluidAudio/Models` and our app cache path

## Building & Running

- macOS 14+, Xcode 16+, **Apple Silicon only** (the int8 Nemotron encoder is ANE-targeted and
  `StreamingNemotronAsrManager` throws on Intel). See the build commands near the top of this file.

### Packages

- WhisperKit: `https://github.com/argmaxinc/WhisperKit`
- FluidAudio: `https://github.com/FluidInference/FluidAudio.git` (link `FluidAudio` to Hex target),
  pinned by revision — see Key Dependencies above before bumping.

### Entitlements (Sandbox)

- `com.apple.security.app-sandbox = true`
- `com.apple.security.network.client = true` (HF downloads)
- `com.apple.security.files.user-selected.read-write = true` (optional import)
- `com.apple.security.automation.apple-events = true` (media control)

### Cache root (Parakeet / Nemotron)

Set at app launch and logged:

```
XDG_CACHE_HOME = ~/Library/Containers/<bundle id>/Data/Library/Application Support/<bundle id>/cache
```

FluidAudio models reside under `Application Support/FluidAudio/Models`. The bundle id is
`com.detherdev.Hex` for Release and `com.detherdev.Hex.debug` for Debug, so the two builds keep
separate caches.

## UI

- Settings → Transcription Model shows a compact list with radio selection, accuracy/speed dots, size on right, and trailing menu / download‑check icon.
- Parakeet and Nemotron are the "featured" models shown by default (`CuratedModelInfo.isFeatured`); Whisper variants live behind "Show more".
- Context menu offers Show in Finder / Delete.

### Notch indicator

`TranscriptionIndicatorView` renders a bar flush with the display notch (`ScreenNotch` measures it;
notchless displays get a centered rounded bar). `activeContent` switches on status:

- `.recording` — a `RecordingTimerLabel` plus **either** `ScrollingWaveform` **or** the live
  transcript, per `HexSettings.notchDisplayMode` (`.waveform` / `.liveText`, default `.liveText`).
  Live text requires a streaming model and non-empty text; otherwise it falls back to the waveform
  so the bar is never empty.
- `.transcribing` / `.prewarming` — indeterminate `ProcessingWaveform`
- `.structuring` — interior clear; a rotating `GeminiProcessingGlow` runs around the pill

### Gemini prompt structuring

Optional, off by default. Rewrites the finished transcript before paste, via named profiles
(Coding / General cleanup / Email & Message / Meeting Notes) with adjustable temperature. The API
key lives in the **login Keychain**, never in `HexSettings`. Failure falls back to the plain
transcript; ESC or a new recording cancels an in-flight call.

## Troubleshooting

- Repeated mic prompts during debug: ensure Debug signing uses "Apple Development" so TCC sticks
- Sandbox network errors (‑1003): add `com.apple.security.network.client = true` (already set)
- Parakeet not detected: ensure it resides under the container path above; downloading from the app places it correctly.
- Model missing after installing a new build: Release and Debug use different bundle ids and therefore different sandbox containers, each with its own model cache. Re-download.
- swift-testing crashes with signal 11 under the Xcode beta: pre-existing, not your change. Run `xcrun swift test --filter <SuiteName>` for the XCTest suites.
- Nemotron shows no live text: check the selected model actually streams (`NemotronModel(rawValue:)` non-nil) and that Notch Display is set to Live Text. If the capture engine fell back to `AVAudioRecorder`, there are no live buffers by design and the transcript is produced from the file on release.

## Changelog Workflow Expectations

1. **Always add a changeset:** Any feature, UX change, or bug fix that ships to users must come with a `.changeset/*.md` fragment. The summary should mention the user-facing impact plus the GitHub issue/PR number (for example, "Improve Fn hotkey stability (#89)").
2. **Use non-interactive changeset creation:** AI agents should use the non-interactive script:
   ```bash
   bun run changeset:add-ai patch "Your summary here"
   bun run changeset:add-ai minor "Add new feature"
   bun run changeset:add-ai major "Breaking change"
   ```
3. **Only create changesets, don't process them:** Agents should only create changeset fragments. The release tool is responsible for running `changeset version` to collect changesets into `CHANGELOG.md` and syncing to `Hex/Resources/changelog.md`.
4. **Reference GitHub issues:** When a change addresses a filed issue, link it in code comments and the changeset entry (`(#123)`) so release notes and Sparkle updates point users back to the discussion. If the work should close an issue, include "Fixes #123" (or "Closes #123") in the commit or PR description so GitHub auto-closes it once merged.

## Git Commit Messages

- Use a concise, descriptive subject line that captures the user-facing impact (roughly 50–70 characters).
- Follow up with as much context as needed in the body. Include the rationale, notable tradeoffs, relevant logs, or reproduction steps—future debugging benefits from having the full story directly in git history.
- Reference any related GitHub issues in the body if the change tracks ongoing work.

## Releasing a New Version

Releases are automated via a local CLI tool that handles building, signing, notarizing, and uploading.

### Prerequisites

1. **AWS credentials** must be set (for S3 uploads):
   ```bash
   export AWS_ACCESS_KEY_ID=...
   export AWS_SECRET_ACCESS_KEY=...
   ```

2. **Notarization credentials** stored in keychain (one-time setup):
   ```bash
   xcrun notarytool store-credentials "AC_PASSWORD"
   ```

3. **Dependencies installed** at project root and in tools:
   ```bash
   bun install                # project root (for changesets)
   cd tools && bun install    # tools dependencies
   ```

### Release Steps

1. **Ensure all changes are committed** - the release tool requires a clean working tree

2. **Ensure changesets exist** - any user-facing change should have a `.changeset/*.md` file:
   ```bash
   bun run changeset:add-ai patch "Fix microphone selection"
   ```

3. **Run the release command** from project root:
   ```bash
   bun run tools/src/cli.ts release
   ```

### What the Release Tool Does

1. Checks for clean working tree
2. Finds pending changesets and applies them (bumps version in `package.json`)
3. Syncs changelog to `Hex/Resources/changelog.md`
4. Updates `Info.plist` and `project.pbxproj` with new version
5. Increments build number
6. Cleans DerivedData and archives with xcodebuild
7. Exports and signs with Developer ID
8. Notarizes app with Apple
9. Creates and signs DMG
10. Notarizes DMG
11. Generates Sparkle appcast
12. Uploads to S3 (versioned DMG + `hex-latest.dmg` + appcast.xml)
13. Commits version changes, creates git tag, pushes
14. Creates GitHub release with DMG and ZIP attachments

### If No Changesets Exist

The tool will prompt you to either:
- Stop and create a changeset (recommended)
- Continue with manual version bump (useful for re-running failed releases)

### Artifacts

Each release produces:
- `Hex-{version}.dmg` - Signed, notarized DMG
- `Hex-{version}.zip` - For Homebrew cask
- `hex-latest.dmg` - Always points to latest
- `appcast.xml` - Sparkle update feed

### Troubleshooting

- **"Working tree is not clean"**: Commit or stash all changes before releasing
- **Notarization fails**: Check Apple ID credentials and app-specific password
- **S3 upload fails**: Verify AWS credentials and bucket permissions
- **Build fails**: Ensure Xcode 16+ and valid code signing certificates
