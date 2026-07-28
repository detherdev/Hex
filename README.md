# xWhisper — Voice → Text

Press-and-hold a hotkey to transcribe your voice and paste the result wherever you're typing.

xWhisper is a personal fork of [Hex](https://github.com/kitlangton/Hex) by Kit Langton. It keeps
Hex's core — on-device transcription, global hotkeys, auto-paste — and adds a notch-based
indicator, streaming models that show text as you speak, and an optional Gemini pass that
restructures dictation into a clean prompt.

> **Apple Silicon only.** The Core ML models (especially the int8 Nemotron encoder) target the
> Neural Engine; Intel Macs are not supported.

Build it yourself with [`scripts/make-dmg.sh`](#packaging) — there's no hosted download.

## What's different from upstream Hex

| Area | xWhisper |
|---|---|
| Indicator | A bar flush with the display notch, with a live recording timer |
| While recording | Scrolling waveform **or** live transcript text (your choice) |
| Models | Adds NVIDIA Nemotron streaming ASR (English + multilingual) |
| After transcribing | Optional Gemini pass that rewrites dictation into a structured prompt |
| Paste | Optional lowercase / punctuation-stripping transforms |
| History | Records transcription time and Gemini time per entry |
| Name | Ships as **xWhisper** (`com.detherdev.Hex`) |

## Transcription models

Settings → Models. Everything runs on-device; each model is downloaded once and cached.

| Model | Size | Languages | Notes |
|---|---|---|---|
| **Parakeet TDT v3** | 650 MB | Multilingual | Default. Fast and accurate. |
| Parakeet TDT v2 | 650 MB | English | |
| **Nemotron Streaming EN** | ~630 MB | English | Streaming — best English accuracy |
| **Nemotron 3.5 Streaming** | ~660 MB | ~40 locales | Streaming — language via prompt conditioning |
| Whisper Tiny | 73 MB | Multilingual | |
| Whisper Base | 140 MB | Multilingual | |
| Whisper Large v3 Turbo | 632 MB | Multilingual | Best accuracy-per-second Whisper |
| Whisper Large v3 | 1.5 GB | Multilingual | Most accurate Whisper, slowest |

### Streaming vs. batch

Parakeet and Whisper transcribe a **finished recording**: you speak, release the hotkey, and the
audio file is decoded.

The **Nemotron** models transcribe *while you speak*. Audio is fed to the model in 1120 ms chunks
from the same capture engine that writes the recording, so a partial transcript is available
continuously — that's what drives the live text in the notch. When you release the hotkey the
session is finalized and **that transcript is what gets pasted**; there is no second decode pass.

Both Nemotron variants use the 1120 ms chunk tier. The 560 ms tier emits increasingly sparse
punctuation over a long session ([FluidAudio#687](https://github.com/FluidInference/FluidAudio/issues/687)),
and larger tiers add latency you can see in the live transcript.

If the app falls back to its `AVAudioRecorder` backend (which publishes no live buffers), the
finished recording is replayed through the same streaming pipeline, so a Nemotron selection never
silently pastes nothing.

## The notch indicator

While recording, a thin bar extends from the display notch showing a live
`seconds.hundredths` timer plus either:

- **Waveform** — a scrolling black-and-white waveform driven by your voice, or
- **Live text** — the streaming transcript, newest words kept in view.

Switch between them in **Settings → General → Notch Display**. Live text needs a streaming
(Nemotron) model; with any other model — or before the first chunk has decoded — the bar falls
back to the waveform, so it's never empty.

While Gemini is processing a transcript, a rotating gradient glow runs around the pill.

On a Mac without a notch, the indicator renders as a centered rounded bar instead.

## AI Prompt Structuring (Gemini)

Settings → AI Prompt Structuring. Optional, off by default. When enabled, each finished transcript
is rewritten by Google Gemini before it's pasted — useful for turning rambling dictation into a
structured prompt for a coding agent.

- **Profiles** — named, editable rewrite prompts: *Coding*, *General cleanup*, *Email & Message*,
  *Meeting Notes*. Each chooses whether to append the verbatim transcript after the result
  (Coding does; the others don't). Add, rename, and delete your own.
- **Temperature** — 0–2, default 0 (deterministic).
- **API key** — stored in your macOS login Keychain, never in the settings file. "Test Connection"
  verifies it.
- **Failure is non-fatal** — if Gemini is unavailable, the plain transcript is pasted instead.

Pressing ESC or starting a new recording cancels an in-flight Gemini call.

## Recording modes

Once you've configured a global hotkey there are two modes:

1. **Press-and-hold** the hotkey, speak, then release to transcribe.
2. **Double-tap** the hotkey to *lock* recording, speak, then **tap** once more to transcribe.

Modifier-only hotkeys (e.g. Option) use a 0.3 s threshold so OS shortcuts don't trigger a
recording. See [`docs/hotkey-semantics.md`](docs/hotkey-semantics.md) for the full behavior.

## Permissions

On first launch, grant **microphone** access (to record) and **accessibility** access (to paste
into other apps).

macOS shows the orange microphone indicator whenever **Super Fast Mode** is on, because that mode
keeps the mic warm for near-instant capture. Turn it off in Settings → General if you'd rather the
indicator only appear while actually recording.

## Building

Requires Apple Silicon, macOS 14+, and Xcode 16+ (this fork is developed against an Xcode beta —
point `DEVELOPER_DIR` at whichever full Xcode you have):

```bash
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer \
xcodebuild build -scheme Hex -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  -skipPackagePluginValidation -skipMacroValidation \
  CODE_SIGNING_ALLOWED=NO
```

The Xcode target and scheme are still named `Hex`; only the product name is `xWhisper`.

Unit tests live in the `HexCore` package:

```bash
cd HexCore && xcrun swift test
```

> Under current Xcode betas the swift-testing runner can crash (signal 11) while the XCTest
> suites pass. Use `xcrun swift test --filter <SuiteName>` to get real results.

### Packaging

`scripts/make-dmg.sh` builds Release, signs with a Developer ID identity straight from the
keychain (no Apple ID login), and produces a drag-to-Applications DMG:

```bash
DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer ./scripts/make-dmg.sh
```

The DMG is not notarized, so the first launch needs **right-click → Open**. To notarize, see
`scripts/notarize.sh`.

## Dependencies

- [FluidAudio](https://github.com/FluidInference/FluidAudio) — Parakeet and Nemotron Core ML ASR.
  Pinned by revision, because Nemotron streaming support and the multilingual tokenizer fix are
  newer than the latest tag.
- [WhisperKit](https://github.com/argmaxinc/WhisperKit) — Whisper Core ML transcription
- [Swift Composable Architecture](https://github.com/pointfreeco/swift-composable-architecture) — state management
- [Sauce](https://github.com/Clipy/Sauce) — keyboard event monitoring
- [Sparkle](https://sparkle-project.org) — updates
- [Inject](https://github.com/krzysztofzablocki/Inject) — SwiftUI hot reload

## Changelog workflow

- **For AI agents:** `bun run changeset:add-ai <type> "summary"` creates a changeset non-interactively.
- **For humans:** `bunx changeset`, then pick `patch`/`minor`/`major` and write a short summary.
- Check what will ship with `bunx changeset status --verbose`.
- `bun run tools/scripts/sync-changelog.ts` mirrors the root `CHANGELOG.md` into
  `Hex/Resources/changelog.md` so the in-app sheet always matches.
- The release tool consumes pending fragments, bumps `package.json` + `Info.plist`, regenerates
  `CHANGELOG.md`, and feeds the resulting section to GitHub + Sparkle.

## Credits

The original design and the overwhelming majority of the code is
[Kit Langton's Hex](https://github.com/kitlangton/Hex) — please direct stars and issue reports
[there](https://github.com/kitlangton/Hex/issues).

## License

MIT. See `LICENSE`.
