//
//  TranscriptionFeature.swift
//  Hex
//
//  Created by Kit Langton on 1/24/25.
//

import AVFoundation
import ComposableArchitecture
import CoreGraphics
import Foundation
import HexCore
import Inject
import SwiftUI
import WhisperKit

private let transcriptionFeatureLogger = HexLog.transcription

@Reducer
struct TranscriptionFeature {
  @ObservableState
  struct State {
    var isRecording: Bool = false
    var isTranscribing: Bool = false
    var isPrewarming: Bool = false
    /// True while the finished transcript is being sent to / processed by Gemini.
    var isStructuring: Bool = false
    var error: String?
    var recordingStartTime: Date?
    var meter: Meter = .init(averagePower: 0, peakPower: 0)
    var sourceAppBundleID: String?
    var sourceAppName: String?
    /// The most recent finished transcript, shown on screen after release.
    /// Cleared when a new recording starts or when cancelled/discarded.
    var transcript: String = ""
    /// Tier C live streaming: stable confirmed text and the in-progress hypothesis tail,
    /// shown while recording when live transcription is enabled.
    var confirmedText: String = ""
    var hypothesisText: String = ""
    @Shared(.hexSettings) var hexSettings: HexSettings
    @Shared(.isRemappingScratchpadFocused) var isRemappingScratchpadFocused: Bool = false
    @Shared(.modelBootstrapState) var modelBootstrapState: ModelBootstrapState
    @Shared(.transcriptionHistory) var transcriptionHistory: TranscriptionHistory
  }

  enum Action {
    case task
    case audioLevelUpdated(Meter)

    // Hotkey actions
    case hotKeyPressed
    case hotKeyReleased

    // Recording flow
    case startRecording
    case stopRecording

    // Cancel/discard flow
    case cancel   // Explicit cancellation with sound
    case discard  // Silent discard (too short/accidental)

    // Transcription result flow
    case transcriptionResult(String, URL, TimeInterval, TimeInterval)
    case transcriptionError(Error, URL?)
    case structuringDidFinish

    // Model availability
    case modelMissing

    // Auto-dismiss the on-screen transcript after a short delay
    case dismissTranscript

    // Tier C live streaming partial-text update
    case liveTranscriptionUpdated(confirmed: String, hypothesis: String)
  }

  enum CancelID {
    case metering
    case recordingStart
    case recordingCleanup
    case transcription
    case transcriptDismiss
    case liveStreaming
  }

  @Dependency(\.transcription) var transcription
  @Dependency(\.recording) var recording
  @Dependency(\.pasteboard) var pasteboard
  @Dependency(\.keyEventMonitor) var keyEventMonitor
  @Dependency(\.soundEffects) var soundEffect
  @Dependency(\.sleepManagement) var sleepManagement
  @Dependency(\.date.now) var now
  @Dependency(\.transcriptPersistence) var transcriptPersistence
  @Dependency(\.continuousClock) var clock
  @Dependency(\.gemini) var gemini
  @Dependency(\.keychain) var keychain

  var body: some ReducerOf<Self> {
    Reduce { state, action in
      switch action {
      // MARK: - Lifecycle / Setup

      case .task:
        // Starts two concurrent effects:
        // 1) Observing audio meter
        // 2) Monitoring hot key events
        // 3) Priming the recorder for instant startup
        return .merge(
          startMeteringEffect(),
          startHotKeyMonitoringEffect(),
          warmUpRecorderEffect()
        )

      // MARK: - Metering

      case let .audioLevelUpdated(meter):
        state.meter = meter
        return .none

      // MARK: - HotKey Flow

      case .hotKeyPressed:
        // If we're transcribing, send a cancel first. Otherwise start recording immediately.
        // We'll decide later (on release) whether to keep or discard the recording.
        return handleHotKeyPressed(isTranscribing: state.isTranscribing || state.isStructuring)

      case .hotKeyReleased:
        // If we're currently recording, then stop. Otherwise, just cancel
        // the delayed "startRecording" effect if we never actually started.
        return handleHotKeyReleased(isRecording: state.isRecording)

      // MARK: - Recording Flow

      case .startRecording:
        return handleStartRecording(&state)

      case .stopRecording:
        return handleStopRecording(&state)

      // MARK: - Transcription Results

      case let .transcriptionResult(result, audioURL, duration, transcriptionDuration):
        return handleTranscriptionResult(&state, result: result, audioURL: audioURL, duration: duration, transcriptionDuration: transcriptionDuration)

      case let .transcriptionError(error, audioURL):
        return handleTranscriptionError(&state, error: error, audioURL: audioURL)

      case .structuringDidFinish:
        state.isStructuring = false
        return .none

      case .modelMissing:
        return .none

      case .dismissTranscript:
        state.transcript = ""
        return .cancel(id: CancelID.transcriptDismiss)

      case let .liveTranscriptionUpdated(confirmed, hypothesis):
        // Ignore late updates that arrive after recording ended.
        guard state.isRecording else { return .none }
        state.confirmedText = confirmed
        state.hypothesisText = hypothesis
        return .none

      // MARK: - Cancel/Discard Flow

      case .cancel:
        // Only cancel if we're in the middle of recording, transcribing, or post-processing
        guard state.isRecording || state.isTranscribing || state.isStructuring else {
          return .none
        }
        return handleCancel(&state)

      case .discard:
        // Silent discard for quick/accidental recordings
        guard state.isRecording else {
          return .none
        }
        return handleDiscard(&state)
      }
    }
  }
}

// MARK: - Effects: Metering & HotKey

private extension TranscriptionFeature {
  /// Effect to begin observing the audio meter.
  func startMeteringEffect() -> Effect<Action> {
    .run { send in
      for await meter in await recording.observeAudioLevel() {
        await send(.audioLevelUpdated(meter))
      }
    }
    .cancellable(id: CancelID.metering, cancelInFlight: true)
  }

  /// Effect to start monitoring hotkey events through the `keyEventMonitor`.
  func startHotKeyMonitoringEffect() -> Effect<Action> {
    .run { send in
      var hotKeyProcessor: HotKeyProcessor = .init(hotkey: HotKey(key: nil, modifiers: [.option]))
      @Shared(.isSettingHotKey) var isSettingHotKey: Bool
      @Shared(.hexSettings) var hexSettings: HexSettings

      // Handle incoming input events (keyboard and mouse)
      let token = keyEventMonitor.handleInputEvent { inputEvent in
        // Skip if the user is currently setting a hotkey
        if isSettingHotKey {
          return false
        }

        // Always keep hotKeyProcessor in sync with current user hotkey preference
        hotKeyProcessor.hotkey = hexSettings.hotkey
        let useDoubleTapOnly = hexSettings.doubleTapLockEnabled && hexSettings.useDoubleTapOnly
        hotKeyProcessor.doubleTapLockEnabled = hexSettings.doubleTapLockEnabled
        hotKeyProcessor.useDoubleTapOnly = useDoubleTapOnly
        hotKeyProcessor.minimumKeyTime = hexSettings.minimumKeyTime

        switch inputEvent {
        case .keyboard(let keyEvent):
          // If Escape is pressed with no modifiers while idle, let's treat that as `cancel`.
          if keyEvent.key == .escape, keyEvent.modifiers.isEmpty,
             hotKeyProcessor.state == .idle
          {
            Task { await send(.cancel) }
            return false
          }

          // Process the key event
          switch hotKeyProcessor.process(keyEvent: keyEvent) {
          case .startRecording:
            // If double-tap lock is triggered, we start recording immediately
            if hotKeyProcessor.state == .doubleTapLock {
              Task { await send(.startRecording) }
            } else {
              Task { await send(.hotKeyPressed) }
            }
            // If the hotkey is purely modifiers, return false to keep it from interfering with normal usage
            // But if useDoubleTapOnly is true, always intercept the key
            return useDoubleTapOnly || keyEvent.key != nil

          case .stopRecording:
            Task { await send(.hotKeyReleased) }
            return false // or `true` if you want to intercept

          case .cancel:
            Task { await send(.cancel) }
            return true

          case .discard:
            Task { await send(.discard) }
            return false // Don't intercept - let the key chord reach other apps

          case .none:
            // If we detect repeated same chord, maybe intercept.
            if let pressedKey = keyEvent.key,
               pressedKey == hotKeyProcessor.hotkey.key,
               keyEvent.modifiers == hotKeyProcessor.hotkey.modifiers
            {
              return true
            }
            return false
          }

        case .mouseClick:
          // Process mouse click - for modifier-only hotkeys, this may cancel/discard
          switch hotKeyProcessor.processMouseClick() {
          case .cancel:
            Task { await send(.cancel) }
            return false // Don't intercept the click itself
          case .discard:
            Task { await send(.discard) }
            return false // Don't intercept the click itself
          case .startRecording, .stopRecording, .none:
            return false
          }
        }
      }

      defer { token.cancel() }

      await withTaskCancellationHandler {
        while !Task.isCancelled {
          try? await Task.sleep(for: .seconds(60))
        }
      } onCancel: {
        token.cancel()
      }
    }
  }

  func warmUpRecorderEffect() -> Effect<Action> {
    .run { _ in
      await recording.warmUpRecorder()
    }
  }
}

// MARK: - HotKey Press/Release Handlers

private extension TranscriptionFeature {
  func handleHotKeyPressed(isTranscribing: Bool) -> Effect<Action> {
    // If already transcribing, cancel first. Otherwise start recording immediately.
    guard isTranscribing else { return .send(.startRecording) }
    return .concatenate(
      .send(.cancel),
      .send(.startRecording)
    )
  }

  func handleHotKeyReleased(isRecording: Bool) -> Effect<Action> {
    // Always stop recording when hotkey is released
    return isRecording ? .send(.stopRecording) : .none
  }
}

// MARK: - Recording Handlers

private extension TranscriptionFeature {
  func handleStartRecording(_ state: inout State) -> Effect<Action> {
    guard state.modelBootstrapState.isModelReady else {
      return .merge(
        .send(.modelMissing),
        .run { _ in soundEffect.play(.cancel) }
      )
    }
    state.isRecording = true
    state.transcript = "" // clear any previously shown transcript
    state.confirmedText = ""
    state.hypothesisText = ""
    let startTime = now
    state.recordingStartTime = startTime

    // Capture the active application
    if let activeApp = NSWorkspace.shared.frontmostApplication {
      state.sourceAppBundleID = activeApp.bundleIdentifier
      state.sourceAppName = activeApp.localizedName
    }
    transcriptionFeatureLogger.notice("Recording started at \(startTime.ISO8601Format())")

    // Live streaming. Nemotron models transcribe *by* streaming, so their session always runs —
    // the display toggle only decides whether the notch shows the text. WhisperKit's live
    // preview stays opt-in and is purely cosmetic (its file-based pass remains authoritative).
    // Parakeet has no streaming API at all.
    let liveModel = state.hexSettings.selectedModel
    let isStreamingModel = NemotronModel(rawValue: liveModel) != nil
    let useLive = isStreamingModel
      || (state.hexSettings.useLiveTranscription && ParakeetModel(rawValue: liveModel) == nil)
    let liveLanguage = state.hexSettings.outputLanguage
    let liveEffect: Effect<Action> = useLive ? .run { send in
      do {
        let options = DecodingOptions(language: liveLanguage, detectLanguage: liveLanguage == nil)
        // Only streaming models consume capture buffers; opening a sink for WhisperKit's live
        // preview would buffer audio nobody drains.
        let audioBuffers = isStreamingModel
          ? await recording.observeAudioBuffers()
          : AsyncStream<AVAudioPCMBuffer> { $0.finish() }
        let stream = try await transcription.startLiveTranscription(liveModel, options, audioBuffers)
        for await update in stream {
          await send(.liveTranscriptionUpdated(confirmed: update.confirmed, hypothesis: update.hypothesis))
        }
      } catch {
        transcriptionFeatureLogger.error("Live transcription failed: \(error.localizedDescription)")
      }
    }
    .cancellable(id: CancelID.liveStreaming, cancelInFlight: true) : .none

    // Prevent system sleep during recording
    return .merge(
      .cancel(id: CancelID.recordingCleanup),
      .cancel(id: CancelID.transcriptDismiss), // a new recording supersedes any pending auto-dismiss
      liveEffect,
      .run { [sleepManagement, preventSleep = state.hexSettings.preventSystemSleep] _ in
        // Play sound immediately for instant feedback
        soundEffect.play(.startRecording)

        if preventSleep {
          await sleepManagement.preventSleep(reason: "Hex Voice Recording")
        }
        guard !Task.isCancelled else {
          if preventSleep {
            await sleepManagement.allowSleep()
          }
          return
        }
        await recording.startRecording()
      }
      .cancellable(id: CancelID.recordingStart, cancelInFlight: true)
    )
  }

  func handleStopRecording(_ state: inout State) -> Effect<Action> {
    state.isRecording = false
    
    let stopTime = now
    let startTime = state.recordingStartTime
    let duration = startTime.map { stopTime.timeIntervalSince($0) } ?? 0

    let decision = RecordingDecisionEngine.decide(
      .init(
        hotkey: state.hexSettings.hotkey,
        minimumKeyTime: state.hexSettings.minimumKeyTime,
        recordingStartTime: state.recordingStartTime,
        currentTime: stopTime
      )
    )

    let startStamp = startTime?.ISO8601Format() ?? "nil"
    let stopStamp = stopTime.ISO8601Format()
    let minimumKeyTime = state.hexSettings.minimumKeyTime
    let hotkeyHasKey = state.hexSettings.hotkey.key != nil
    transcriptionFeatureLogger.notice(
      "Recording stopped duration=\(String(format: "%.3f", duration))s start=\(startStamp) stop=\(stopStamp) decision=\(String(describing: decision)) minimumKeyTime=\(String(format: "%.2f", minimumKeyTime)) hotkeyHasKey=\(hotkeyHasKey)"
    )

    guard decision == .proceedToTranscription else {
      // If the user recorded for less than minimumKeyTime and the hotkey is modifier-only,
      // discard the audio to avoid accidental triggers.
      transcriptionFeatureLogger.notice("Discarding short recording per decision \(String(describing: decision))")
      return handleDiscard(&state)
    }

    // Otherwise, proceed to transcription
    state.isTranscribing = true
    state.error = nil
    let model = state.hexSettings.selectedModel
    let language = state.hexSettings.outputLanguage

    state.isPrewarming = true

    return .merge(
      .cancel(id: CancelID.recordingStart),
      .cancel(id: CancelID.liveStreaming),
      .run { [sleepManagement] send in
        // Allow system to sleep again
        await sleepManagement.allowSleep()

        // Release the WhisperKit live transcriber before the authoritative file-based pass runs
        // (they share one instance). A Nemotron session is deliberately left open here — it
        // holds the audio the user just spoke, and `transcribe` finalizes it into the result.
        await transcription.stopLiveTranscription()

        var audioURL: URL?
        defer {
          if let audioURL {
            FileManager.default.removeItemIfExists(at: audioURL)
          }
        }
        do {
          let capturedURL = await recording.stopRecording()
          audioURL = capturedURL
          guard !Task.isCancelled else { return }
          soundEffect.play(.stopRecording)

          // Create transcription options with the selected language
          // Note: cap concurrency to avoid audio I/O overloads on some Macs
          let decodeOptions = DecodingOptions(
            language: language,
            detectLanguage: language == nil, // Only auto-detect if no language specified
            chunkingStrategy: .vad,
          )

          let transcribeStart = Date()
          let result = try await transcription.transcribe(capturedURL, model, decodeOptions) { _ in }
          let transcriptionDuration = Date().timeIntervalSince(transcribeStart)

          transcriptionFeatureLogger.notice("Transcribed audio from \(capturedURL.lastPathComponent) to text length \(result.count)")
          audioURL = nil
          await send(.transcriptionResult(result, capturedURL, duration, transcriptionDuration))
        } catch {
          transcriptionFeatureLogger.error("Transcription failed: \(error.localizedDescription)")
          await send(.transcriptionError(error, nil))
        }
      }
      .cancellable(id: CancelID.transcription)
    )
  }
}

// MARK: - Transcription Handlers

private extension TranscriptionFeature {
  func handleTranscriptionResult(
    _ state: inout State,
    result: String,
    audioURL: URL,
    duration: TimeInterval,
    transcriptionDuration: TimeInterval
  ) -> Effect<Action> {
    state.isTranscribing = false
    state.isPrewarming = false

    // Check for force quit command (emergency escape hatch)
    if ForceQuitCommandDetector.matches(result) {
      transcriptionFeatureLogger.fault("Force quit voice command recognized; terminating Hex.")
      return .run { _ in
        FileManager.default.removeItemIfExists(at: audioURL)
        await MainActor.run {
          NSApp.terminate(nil)
        }
      }
    }

    // Drop WhisperKit's non-speech placeholders (e.g. "[BLANK_AUDIO]", "(silence)") so nothing
    // is pasted when there was no speech.
    let result = NonSpeechFilter.clean(result)

    // If empty text, nothing else to do
    guard !result.isEmpty else {
      state.transcript = ""
      return .run { _ in
        FileManager.default.removeItemIfExists(at: audioURL)
      }
    }

    transcriptionFeatureLogger.info("Raw transcription: '\(result, privacy: .private)'")
    let remappings = state.hexSettings.wordRemappings
    let removalsEnabled = state.hexSettings.wordRemovalsEnabled
    let removals = state.hexSettings.wordRemovals
    let modifiedResult: String
    if state.isRemappingScratchpadFocused {
      modifiedResult = result
      transcriptionFeatureLogger.info("Scratchpad focused; skipping word modifications")
    } else {
      var output = result
      if removalsEnabled {
        let removedResult = WordRemovalApplier.apply(output, removals: removals)
        if removedResult != output {
          let enabledRemovalCount = removals.filter(\.isEnabled).count
          transcriptionFeatureLogger.info("Applied \(enabledRemovalCount) word removal(s)")
        }
        output = removedResult
      }
      let remappedResult = WordRemappingApplier.apply(output, remappings: remappings)
      if remappedResult != output {
        transcriptionFeatureLogger.info("Applied \(remappings.count) word remapping(s)")
      }
      let formattedResult = TranscriptFormattingApplier.apply(
        remappedResult,
        lowercase: state.hexSettings.lowercaseTranscripts,
        removePunctuation: state.hexSettings.removePunctuation
      )
      if formattedResult != remappedResult {
        transcriptionFeatureLogger.info("Applied paste formatting")
      }
      modifiedResult = formattedResult
    }

    // Surface the finished transcript on screen (monitor only; paste still happens below).
    // The final file-based result replaces any live streaming partials.
    state.transcript = modifiedResult
    state.confirmedText = ""
    state.hypothesisText = ""

    guard !modifiedResult.isEmpty else {
      return .run { _ in
        FileManager.default.removeItemIfExists(at: audioURL)
      }
    }

    let sourceAppBundleID = state.sourceAppBundleID
    let sourceAppName = state.sourceAppName
    let transcriptionHistory = state.$transcriptionHistory

    // Optional Gemini prompt structuring. When enabled with a stored API key, the
    // post-processed transcript is rewritten into a structured coding prompt; the
    // spec + the original transcript is then pasted. On any Gemini failure we fall
    // back to pasting the transcript unchanged so a network error never loses a
    // dictation. (The on-screen transcript still shows what you actually said.)
    let geminiEnabled = state.hexSettings.geminiPromptStructuringEnabled
    let geminiModel = state.hexSettings.geminiModel
    let geminiProfile = state.hexSettings.activeGeminiProfile
    let geminiSystemPrompt = geminiProfile?.prompt ?? GeminiPromptStructuring.defaultSystemPrompt
    let geminiAppendTranscript = geminiProfile?.appendTranscript ?? true
    let geminiTemperature = state.hexSettings.geminiTemperature
    let geminiAPIKey = geminiEnabled ? (keychain.get(GeminiClient.apiKeyAccount) ?? "") : ""
    let shouldStructure = geminiEnabled && !geminiAPIKey.isEmpty
    if geminiEnabled, geminiAPIKey.isEmpty {
      transcriptionFeatureLogger.info("Gemini structuring enabled but no API key set; pasting transcript unchanged")
    }
    // Keep the notch visible with a "processing" animation while Gemini works.
    state.isStructuring = shouldStructure

    return .merge(
      .run { send in
        do {
          var finalResult = modifiedResult
          var geminiDuration: TimeInterval? = nil
          if shouldStructure {
            let geminiStart = Date()
            do {
              let spec = try await gemini.structurePrompt(
                modifiedResult,
                geminiAPIKey,
                geminiModel,
                geminiSystemPrompt,
                geminiTemperature
              )
              geminiDuration = Date().timeIntervalSince(geminiStart)
              // Coding-style profiles append the verbatim transcript; others (email, notes,
              // cleanup) paste only the rewritten text.
              finalResult = geminiAppendTranscript
                ? GeminiPromptStructuring.assemble(spec: spec, transcript: modifiedResult)
                : (spec.isEmpty ? modifiedResult : spec)
            } catch is CancellationError {
              // Recording was cancelled/superseded — don't paste anything.
              return
            } catch {
              transcriptionFeatureLogger.error("Gemini prompt structuring failed; pasting transcript unchanged. \(error.localizedDescription, privacy: .public)")
              finalResult = modifiedResult
            }
            // Hide the processing animation just before the paste.
            await send(.structuringDidFinish)
          }
          try await finalizeRecordingAndStoreTranscript(
            result: finalResult,
            duration: duration,
            sourceAppBundleID: sourceAppBundleID,
            sourceAppName: sourceAppName,
            audioURL: audioURL,
            transcriptionHistory: transcriptionHistory,
            transcriptionDuration: transcriptionDuration,
            geminiDuration: geminiDuration
          )
        } catch {
          await send(.transcriptionError(error, audioURL))
        }
      }
      .cancellable(id: CancelID.transcription),
      // Auto-dismiss the on-screen transcript after a short delay so it does not
      // linger over the desktop until the next recording. cancelInFlight resets
      // the timer if another transcript arrives first.
      .run { send in
        try await clock.sleep(for: .seconds(4))
        await send(.dismissTranscript)
      }
      .cancellable(id: CancelID.transcriptDismiss, cancelInFlight: true)
    )
  }

  func handleTranscriptionError(
    _ state: inout State,
    error: Error,
    audioURL: URL?
  ) -> Effect<Action> {
    state.isTranscribing = false
    state.isPrewarming = false
    state.isStructuring = false
    state.error = error.localizedDescription
    
    if let audioURL {
      FileManager.default.removeItemIfExists(at: audioURL)
    }

    return .none
  }

  /// Move file to permanent location, create a transcript record, paste text, and play sound.
  func finalizeRecordingAndStoreTranscript(
    result: String,
    duration: TimeInterval,
    sourceAppBundleID: String?,
    sourceAppName: String?,
    audioURL: URL,
    transcriptionHistory: Shared<TranscriptionHistory>,
    transcriptionDuration: TimeInterval?,
    geminiDuration: TimeInterval?
  ) async throws {
    @Shared(.hexSettings) var hexSettings: HexSettings

    if hexSettings.saveTranscriptionHistory {
      let transcript = try await transcriptPersistence.save(
        result,
        audioURL,
        duration,
        sourceAppBundleID,
        sourceAppName,
        transcriptionDuration,
        geminiDuration
      )

      transcriptionHistory.withLock { history in
        history.history.insert(transcript, at: 0)

        if let maxEntries = hexSettings.maxHistoryEntries, maxEntries > 0 {
          while history.history.count > maxEntries {
            if let removedTranscript = history.history.popLast() {
              Task {
                 try? await transcriptPersistence.deleteAudio(removedTranscript)
              }
            }
          }
        }
      }
    } else {
      FileManager.default.removeItemIfExists(at: audioURL)
    }

    await pasteboard.paste(result)
    soundEffect.play(.pasteTranscript)
  }
}

// MARK: - Cancel/Discard Handlers

private extension TranscriptionFeature {
  func handleCancel(_ state: inout State) -> Effect<Action> {
    let wasRecording = state.isRecording
    state.isTranscribing = false
    state.isRecording = false
    state.isPrewarming = false
    state.isStructuring = false
    state.transcript = ""
    state.confirmedText = ""
    state.hypothesisText = ""

    return .merge(
      .cancel(id: CancelID.transcription),
      .cancel(id: CancelID.recordingStart),
      .cancel(id: CancelID.liveStreaming),
      .run { _ in await transcription.cancelLiveTranscription() },
      .run { [sleepManagement] _ in
        // Allow system to sleep again
        await sleepManagement.allowSleep()
        guard wasRecording else {
          soundEffect.play(.cancel)
          return
        }
        // Stop the recording to release microphone access
        let url = await recording.stopRecording()
        guard !Task.isCancelled else { return }
        FileManager.default.removeItemIfExists(at: url)
        soundEffect.play(.cancel)
      }
      .cancellable(id: CancelID.recordingCleanup, cancelInFlight: true)
    )
  }

  func handleDiscard(_ state: inout State) -> Effect<Action> {
    state.isRecording = false
    state.isPrewarming = false
    state.isStructuring = false
    state.transcript = ""
    state.confirmedText = ""
    state.hypothesisText = ""

    // Silently discard - no sound effect
    return .merge(
      .cancel(id: CancelID.recordingStart),
      .cancel(id: CancelID.liveStreaming),
      .run { _ in await transcription.cancelLiveTranscription() },
      .run { [sleepManagement] _ in
        // Allow system to sleep again
        await sleepManagement.allowSleep()
        let url = await recording.stopRecording()
        guard !Task.isCancelled else { return }
        FileManager.default.removeItemIfExists(at: url)
      }
      .cancellable(id: CancelID.recordingCleanup, cancelInFlight: true)
    )
  }
}

// MARK: - View

struct TranscriptionView: View {
  @Bindable var store: StoreOf<TranscriptionFeature>
  @ObserveInjection var inject

  var status: TranscriptionIndicatorView.Status {
    if store.isStructuring {
      return .structuring
    } else if store.isTranscribing {
      return .transcribing
    } else if store.isRecording {
      return .recording
    } else if store.isPrewarming {
      return .prewarming
    } else {
      return .hidden
    }
  }

  /// Rolling live transcript for the notch. Streaming models emit one growing partial, so the
  /// hypothesis tail is simply appended to the confirmed text.
  var liveText: String {
    [store.confirmedText, store.hypothesisText]
      .filter { !$0.isEmpty }
      .joined(separator: " ")
  }

  var body: some View {
    // While recording the notch bar shows either the scrolling waveform or the live transcript,
    // per Settings. The finished transcript is pasted into the focused app either way.
    TranscriptionIndicatorView(
      status: status,
      meter: store.meter,
      recordingStartTime: store.recordingStartTime,
      liveText: liveText,
      displayMode: store.hexSettings.notchDisplayMode
    )
    .task {
      await store.send(.task).finish()
    }
    .enableInjection()
  }
}

// MARK: - Non-speech placeholder filter

/// Removes Whisper's non-speech placeholder tokens (e.g. "[BLANK_AUDIO]", "(silence)", "[MUSIC]")
/// so silence/noise doesn't get pasted as bracketed text.
private enum NonSpeechFilter {
  private static let tokens = [
    "blank[ _]?audio", "silence", "inaudible", "music", "noise",
    "applause", "laughter", "no speech", "sound",
  ]

  static func clean(_ text: String) -> String {
    var output = text
    for token in tokens {
      for (open, close) in [("\\[", "\\]"), ("\\(", "\\)")] {
        output = output.replacingOccurrences(
          of: "\(open)\\s*\(token)\\s*\(close)",
          with: "",
          options: [.regularExpression, .caseInsensitive]
        )
      }
    }
    return output.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

// MARK: - Force Quit Command

private enum ForceQuitCommandDetector {
  static func matches(_ text: String) -> Bool {
    let normalized = normalize(text)
    return normalized == "force quit hex now" || normalized == "force quit hex"
  }

  private static func normalize(_ text: String) -> String {
    text
      .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
      .components(separatedBy: CharacterSet.alphanumerics.inverted)
      .filter { !$0.isEmpty }
      .joined(separator: " ")
  }
}
