//
//  TranscriptionClient.swift
//  Hex
//
//  Created by Kit Langton on 1/24/25.
//

import AVFoundation
import Dependencies
import DependenciesMacros
import Foundation
import HexCore
import WhisperKit

private let transcriptionLogger = HexLog.transcription
private let modelsLogger = HexLog.models
private let parakeetLogger = HexLog.parakeet

/// A client that downloads and loads WhisperKit models, then transcribes audio files using the loaded model.
/// Exposes progress callbacks to report overall download-and-load percentage and transcription progress.
/// A single real-time update from live streaming transcription.
/// `confirmed` is stable text; `hypothesis` is the in-progress tail that may still change.
struct LiveTranscriptionUpdate: Sendable, Equatable {
  var confirmed: String
  var hypothesis: String
}

@DependencyClient
struct TranscriptionClient {
  /// Transcribes an audio file at the specified `URL` using the named `model`.
  /// Reports transcription progress via `progressCallback`.
  var transcribe: @Sendable (URL, String, DecodingOptions, @escaping (Progress) -> Void) async throws -> String

  /// Starts real-time streaming transcription, returning a stream of (confirmed, hypothesis)
  /// updates. WhisperKit models run their own capture; Nemotron models consume `audioBuffers`
  /// from Hex's capture engine. Parakeet has no streaming API and yields nothing.
  var startLiveTranscription: @Sendable (String, DecodingOptions, AsyncStream<AVAudioPCMBuffer>) async throws -> AsyncStream<LiveTranscriptionUpdate>

  /// Stops any in-progress live streaming transcription and releases its audio engine.
  ///
  /// A Nemotron session is intentionally left open so `transcribe` can finalize it — use
  /// `cancelLiveTranscription` to abandon it instead.
  var stopLiveTranscription: @Sendable () async -> Void

  /// Abandons an in-progress streaming session without producing a transcript.
  var cancelLiveTranscription: @Sendable () async -> Void

  /// Ensures a model is downloaded (if missing) and loaded into memory, reporting progress via `progressCallback`.
  var downloadModel: @Sendable (String, @escaping (Progress) -> Void) async throws -> Void

  /// Deletes a model from disk if it exists
  var deleteModel: @Sendable (String) async throws -> Void

  /// Checks if a named model is already downloaded on this system.
  var isModelDownloaded: @Sendable (String) async -> Bool = { _ in false }

  /// Fetches a recommended set of models for the user's hardware from Hugging Face's `argmaxinc/whisperkit-coreml`.
  var getRecommendedModels: @Sendable () async throws -> ModelSupport

  /// Lists all model variants found in `argmaxinc/whisperkit-coreml`.
  var getAvailableModels: @Sendable () async throws -> [String]
}

extension TranscriptionClient: DependencyKey {
  static var liveValue: Self {
    let live = TranscriptionClientLive()
    return Self(
      transcribe: { try await live.transcribe(url: $0, model: $1, options: $2, progressCallback: $3) },
      startLiveTranscription: { try await live.startLiveTranscription(model: $0, options: $1, audioBuffers: $2) },
      stopLiveTranscription: { await live.stopLiveTranscription() },
      cancelLiveTranscription: { await live.cancelLiveTranscription() },
      downloadModel: { try await live.ensureModelLoaded($0, progressCallback: $1) },
      deleteModel: { try await live.deleteModel(variant: $0) },
      isModelDownloaded: { await live.isModelDownloaded($0) },
      getRecommendedModels: { await live.getRecommendedModels() },
      getAvailableModels: { try await live.getAvailableModels() }
    )
  }
}

extension DependencyValues {
  var transcription: TranscriptionClient {
    get { self[TranscriptionClient.self] }
    set { self[TranscriptionClient.self] = newValue }
  }
}

/// An `actor` that manages WhisperKit models by downloading (from Hugging Face),
//  loading them into memory, and then performing transcriptions.

actor TranscriptionClientLive {
  // MARK: - Stored Properties

  /// The current in-memory `WhisperKit` instance, if any.
  private var whisperKit: WhisperKit?

  /// The name of the currently loaded model, if any.
  private var currentModelName: String?
  private var parakeet: ParakeetClient = ParakeetClient()
  private var nemotron: NemotronClient = NemotronClient()

  /// Feeds capture buffers to a Nemotron session; completes when the recording's buffer stream
  /// ends, which is what lets `transcribe` finalize without racing the last chunk of audio.
  private var nemotronFeedTask: Task<Void, Never>?

  /// Live streaming transcriber (Tier C) and the task running its realtime loop, if active.
  private var liveTranscriber: AudioStreamTranscriber?
  private var liveStreamTask: Task<Void, Never>?

  /// In-flight model download/load, kept in a detached task so it survives cancellation of the
  /// caller (e.g. a new recording cancelling the previous transcription) and dedupes concurrent
  /// callers requesting the same model. Cleared only when the download itself finishes.
  private var inFlightLoad: (model: String, generation: Int, task: Task<Void, Error>)?
  private var loadGeneration = 0

  /// The base folder under which we store model data (e.g., ~/Library/Application Support/...).
  private lazy var modelsBaseFolder: URL = {
    do {
      return try URL.hexModelsDirectory
    } catch {
      fatalError("Could not create Application Support folder: \(error)")
    }
  }()

  // MARK: - Public Methods

  /// Ensures `variant` is downloaded+loaded, but runs the actual download in a detached task so it
  /// survives cancellation of the caller (a new recording cancels the previous transcription — that
  /// must NOT abort a long model download), and dedupes concurrent callers for the same model.
  func ensureModelLoaded(_ variant: String, progressCallback: @escaping (Progress) -> Void) async throws {
    // Join an in-flight download for the same model instead of starting a duplicate.
    if let existing = inFlightLoad, existing.model == variant {
      try await existing.task.value
      return
    }
    loadGeneration += 1
    let generation = loadGeneration
    // Unstructured task: NOT cancelled when the calling effect (transcription) is cancelled, so a
    // new recording can't abort the download.
    let task = Task { try await self.downloadAndLoadModel(variant: variant, progressCallback: progressCallback) }
    inFlightLoad = (variant, generation, task)
    // Clear the slot when the DOWNLOAD finishes (not when a caller is cancelled), so cancelled
    // callers never orphan the download or spawn a duplicate.
    Task { [weak self] in
      _ = try? await task.value
      await self?.clearInFlightLoad(generation)
    }
    try await task.value
  }

  private func clearInFlightLoad(_ generation: Int) {
    if inFlightLoad?.generation == generation { inFlightLoad = nil }
  }

  /// Ensures the given `variant` model is downloaded and loaded, reporting
  /// overall progress (0%–50% for downloading, 50%–100% for loading).
  func downloadAndLoadModel(variant: String, progressCallback: @escaping (Progress) -> Void) async throws {
    // If Parakeet, use Parakeet client path
    if isParakeet(variant) {
      try await parakeet.ensureLoaded(modelName: variant, progress: progressCallback)
      currentModelName = variant
      return
    }
    // Nemotron streaming models. Language is left to auto here; `startLiveTranscription` and
    // `transcribe` re-apply the user's choice once decoding options are known.
    if isNemotron(variant) {
      try await nemotron.ensureLoaded(modelName: variant, language: nil, progress: progressCallback)
      currentModelName = variant
      return
    }
    // Switching away from Nemotron: drop its ~600MB encoder rather than keeping it resident
    // behind an unrelated selection.
    await nemotron.unloadModels()
    // Resolve wildcard patterns (e.g., "distil*large-v3") to a concrete variant
    let variant = await resolveVariant(variant)
    // Special handling for corrupted or malformed variant names
    if variant.isEmpty {
      throw NSError(
        domain: "TranscriptionClient",
        code: -3,
        userInfo: [
          NSLocalizedDescriptionKey: "Cannot download model: Empty model name",
        ]
      )
    }

    let overallProgress = Progress(totalUnitCount: 100)
    overallProgress.completedUnitCount = 0
    progressCallback(overallProgress)

    modelsLogger.info("Preparing model download and load for \(variant)")

    // 1) Model download phase (0-50% progress)
    if !(await isModelDownloaded(variant)) {
      try await downloadModelIfNeeded(variant: variant) { downloadProgress in
        let fraction = downloadProgress.fractionCompleted * 0.5
        overallProgress.completedUnitCount = Int64(fraction * 100)
        progressCallback(overallProgress)
      }
    } else {
      // Skip download phase if already downloaded
      overallProgress.completedUnitCount = 50
      progressCallback(overallProgress)
    }

    // 2) Model loading phase (50-100% progress)
    try await loadWhisperKitModel(variant) { loadingProgress in
      let fraction = 0.5 + (loadingProgress.fractionCompleted * 0.5)
      overallProgress.completedUnitCount = Int64(fraction * 100)
      progressCallback(overallProgress)
    }

    // Final progress update
    overallProgress.completedUnitCount = 100
    progressCallback(overallProgress)
  }

  /// Deletes a model from disk if it exists
  func deleteModel(variant: String) async throws {
    if isParakeet(variant) {
      try await parakeet.deleteCaches(modelName: variant)
      if currentModelName == variant { unloadCurrentModel() }
      return
    }
    if isNemotron(variant) {
      try await nemotron.deleteCaches(modelName: variant)
      if currentModelName == variant { unloadCurrentModel() }
      return
    }
    let modelFolder = modelPath(for: variant)

    // Check if the model exists
    guard FileManager.default.fileExists(atPath: modelFolder.path) else {
      // Model doesn't exist, nothing to delete
      return
    }

    // If this is the currently loaded model, unload it first
    if currentModelName == variant {
      unloadCurrentModel()
    }

    // Delete the model directory
    try FileManager.default.removeItem(at: modelFolder)

    modelsLogger.info("Deleted model \(variant)")
  }

  /// Returns `true` if the model is already downloaded to the local folder.
  /// Performs a thorough check to ensure the model files are actually present and usable.
  func isModelDownloaded(_ modelName: String) async -> Bool {
    if isParakeet(modelName) {
      let available = await parakeet.isModelAvailable(modelName)
      parakeetLogger.debug("Parakeet available? \(available)")
      return available
    }
    if isNemotron(modelName) {
      return await nemotron.isModelAvailable(modelName)
    }
    let modelFolderPath = modelPath(for: modelName).path
    let fileManager = FileManager.default

    // First, check if the basic model directory exists
    guard fileManager.fileExists(atPath: modelFolderPath) else {
      // Don't print logs that would spam the console
      return false
    }

    do {
      // Check if the directory has actual model files in it
      let contents = try fileManager.contentsOfDirectory(atPath: modelFolderPath)

      // Model should have multiple files and certain key components
      guard !contents.isEmpty else {
        return false
      }

      // Check for specific model structure - need both tokenizer and model files
      let hasModelFiles = contents.contains { $0.hasSuffix(".mlmodelc") || $0.contains("model") }
      let tokenizerFolderPath = tokenizerPath(for: modelName).path
      let hasTokenizer = fileManager.fileExists(atPath: tokenizerFolderPath)

      // Both conditions must be true for a model to be considered downloaded
      return hasModelFiles && hasTokenizer
    } catch {
      return false
    }
  }

  /// Returns a list of recommended models based on current device hardware.
  func getRecommendedModels() async -> ModelSupport {
    await WhisperKit.recommendedRemoteModels()
  }

  /// Lists all model variants available in the `argmaxinc/whisperkit-coreml` repository.
  func getAvailableModels() async throws -> [String] {
    var names = try await WhisperKit.fetchAvailableModels()
    #if canImport(FluidAudio)
    for model in NemotronModel.allCases.reversed() {
      if !names.contains(model.identifier) { names.insert(model.identifier, at: 0) }
    }
    for model in ParakeetModel.allCases.reversed() {
      if !names.contains(model.identifier) { names.insert(model.identifier, at: 0) }
    }
    #endif
    return names
  }

  /// Transcribes the audio file at `url` using a `model` name.
  /// If the model is not yet loaded (or if it differs from the current model), it is downloaded and loaded first.
  /// Transcription progress can be monitored via `progressCallback`.
  func transcribe(
    url: URL,
    model: String,
    options: DecodingOptions,
    progressCallback: @escaping (Progress) -> Void
  ) async throws -> String {
    let startAll = Date()
    // Nemotron already consumed this audio while the user was speaking, so "transcribing" here
    // just means closing out the streaming session. If no live audio reached it (the
    // AVAudioRecorder fallback backend publishes no buffers), replay the finished file through
    // the same pipeline so the selection still yields a transcript.
    if isNemotron(model) {
      try await ensureModelLoaded(model, progressCallback: progressCallback)
      await nemotron.ensureLanguage(options.language)

      // Wait for every captured buffer to be fed before finalizing.
      await nemotronFeedTask?.value
      nemotronFeedTask = nil

      let text: String
      if await nemotron.hasReceivedAudio {
        text = try await nemotron.finishSession()
      } else {
        transcriptionLogger.notice("No live audio reached Nemotron; falling back to file decode")
        text = try await nemotron.transcribeFile(url)
      }
      transcriptionLogger.info(
        "Nemotron request total elapsed \(String(format: "%.2f", Date().timeIntervalSince(startAll)))s"
      )
      return text
    }
    if isParakeet(model) {
      transcriptionLogger.notice("Transcribing with Parakeet model=\(model) file=\(url.lastPathComponent)")
      let startLoad = Date()
      try await ensureModelLoaded(model) { p in
        progressCallback(p)
      }
      transcriptionLogger.info("Parakeet ensureLoaded took \(String(format: "%.2f", Date().timeIntervalSince(startLoad)))s")
      let preparedClip = try ParakeetClipPreparer.ensureMinimumDuration(url: url, logger: parakeetLogger)
      defer { preparedClip.cleanup() }
      let startTx = Date()
      let text = try await parakeet.transcribe(preparedClip.url)
      transcriptionLogger.info("Parakeet transcription took \(String(format: "%.2f", Date().timeIntervalSince(startTx)))s")
      transcriptionLogger.info("Parakeet request total elapsed \(String(format: "%.2f", Date().timeIntervalSince(startAll)))s")
      return text
    }
    let model = await resolveVariant(model)
    // Load or switch to the required model if needed.
    if whisperKit == nil || model != currentModelName {
      unloadCurrentModel()
      let startLoad = Date()
      try await ensureModelLoaded(model) { p in
        // Debug logging, or scale as desired:
        progressCallback(p)
      }
      let loadDuration = Date().timeIntervalSince(startLoad)
      transcriptionLogger.info("WhisperKit ensureLoaded model=\(model) took \(String(format: "%.2f", loadDuration))s")
    }

    guard let whisperKit = whisperKit else {
      throw NSError(
        domain: "TranscriptionClient",
        code: -1,
        userInfo: [
          NSLocalizedDescriptionKey: "Failed to initialize WhisperKit for model: \(model)",
        ]
      )
    }

    // Perform the transcription.
    transcriptionLogger.notice("Transcribing with WhisperKit model=\(model) file=\(url.lastPathComponent)")
    let startTx = Date()
    let results = try await whisperKit.transcribe(audioPath: url.path, decodeOptions: options)
    transcriptionLogger.info("WhisperKit transcription took \(String(format: "%.2f", Date().timeIntervalSince(startTx)))s")
    transcriptionLogger.info("WhisperKit request total elapsed \(String(format: "%.2f", Date().timeIntervalSince(startAll)))s")

    // Concatenate results from all segments.
    let text = results.map(\.text).joined(separator: " ")
    return text
  }

  // MARK: - Live Streaming (Tier C)

  /// Starts WhisperKit's real-time `AudioStreamTranscriber` using the already-loaded model,
  /// streaming confirmed + hypothesis text. WhisperKit runs its own audio capture; the file-based
  /// `transcribe` on release remains the source of truth for the pasted text.
  func startLiveTranscription(
    model: String,
    options: DecodingOptions,
    audioBuffers: AsyncStream<AVAudioPCMBuffer>
  ) async throws -> AsyncStream<LiveTranscriptionUpdate> {
    // Parakeet/FluidAudio has no streaming API — nothing to stream.
    guard !isParakeet(model) else { return AsyncStream { $0.finish() } }

    // Nemotron consumes Hex's own capture buffers, so no second microphone engine is needed.
    if isNemotron(model) {
      try await ensureModelLoaded(model) { _ in }
      await nemotron.ensureLanguage(options.language)
      let partials = try await nemotron.startSession(modelName: model)

      // Feed capture buffers until the recording ends and the stream finishes. `transcribe`
      // awaits this task so the final chunk is always decoded before `finish()`.
      nemotronFeedTask?.cancel()
      nemotronFeedTask = Task { [nemotron] in
        for await buffer in audioBuffers {
          do {
            try await nemotron.append(buffer)
          } catch {
            transcriptionLogger.error("Nemotron append failed: \(error.localizedDescription)")
          }
        }
      }

      // Nemotron emits a single rolling partial rather than confirmed/hypothesis segments.
      return AsyncStream { continuation in
        let relay = Task {
          for await partial in partials {
            continuation.yield(LiveTranscriptionUpdate(confirmed: partial, hypothesis: ""))
          }
          continuation.finish()
        }
        continuation.onTermination = { _ in relay.cancel() }
      }
    }

    // Ensure no prior session is running.
    await stopLiveTranscription()

    // Reuse the resident model, loading it only if needed (same guard as `transcribe`).
    let resolved = await resolveVariant(model)
    if whisperKit == nil || resolved != currentModelName {
      unloadCurrentModel()
      try await downloadAndLoadModel(variant: resolved) { _ in }
    }
    guard let whisperKit, let tokenizer = whisperKit.tokenizer else {
      return AsyncStream { $0.finish() }
    }

    let (stream, continuation) = AsyncStream<LiveTranscriptionUpdate>.makeStream()
    let transcriber = AudioStreamTranscriber(
      audioEncoder: whisperKit.audioEncoder,
      featureExtractor: whisperKit.featureExtractor,
      segmentSeeker: whisperKit.segmentSeeker,
      textDecoder: whisperKit.textDecoder,
      tokenizer: tokenizer,
      audioProcessor: AudioProcessor(),
      decodingOptions: options
    ) { _, newState in
      let confirmed = newState.confirmedSegments.map(\.text).joined(separator: " ")
      let hypothesis = newState.unconfirmedSegments.map(\.text).joined(separator: " ")
      continuation.yield(LiveTranscriptionUpdate(confirmed: confirmed, hypothesis: hypothesis))
    }

    liveTranscriber = transcriber
    liveStreamTask = Task {
      do {
        try await transcriber.startStreamTranscription()
      } catch {
        transcriptionLogger.error("Live transcription stopped: \(error.localizedDescription)")
      }
      continuation.finish()
    }
    return stream
  }

  /// Stops live streaming and waits for the realtime loop to fully exit so the model is free for
  /// the file-based transcription that runs on hotkey release.
  func stopLiveTranscription() async {
    await liveTranscriber?.stopStreamTranscription()
    await liveStreamTask?.value
    liveStreamTask = nil
    liveTranscriber = nil
  }

  /// Abandons an in-progress streaming session (cancel/discard) without producing a transcript.
  func cancelLiveTranscription() async {
    await stopLiveTranscription()
    nemotronFeedTask?.cancel()
    nemotronFeedTask = nil
    await nemotron.cancelSession()
  }

  // MARK: - Private Helpers

  /// Resolve wildcard patterns (e.g. "distil*large-v3") to a concrete model name.
  /// Preference: downloaded > non-turbo > any match.
  private func resolveVariant(_ variant: String) async -> String {
    guard variant.contains("*") || variant.contains("?") else { return variant }

    let names: [String]
    do { names = try await WhisperKit.fetchAvailableModels() } catch { return variant }

    // Build tuple array with download status for matching models
    var models: [(name: String, isDownloaded: Bool)] = []
    for name in names where ModelPatternMatcher.matches(variant, name) {
      models.append((name, await isModelDownloaded(name)))
    }

    return ModelPatternMatcher.resolvePattern(variant, from: models) ?? variant
  }

  private func isParakeet(_ name: String) -> Bool {
    ParakeetModel(rawValue: name) != nil
  }

  private func isNemotron(_ name: String) -> Bool {
    NemotronModel(rawValue: name) != nil
  }

  /// Creates or returns the local folder (on disk) for a given `variant` model.
  private func modelPath(for variant: String) -> URL {
    // Remove any possible path traversal or invalid characters from variant name
    let sanitizedVariant = variant.components(separatedBy: CharacterSet(charactersIn: "./\\")).joined(separator: "_")

    return modelsBaseFolder
      .appendingPathComponent("argmaxinc")
      .appendingPathComponent("whisperkit-coreml")
      .appendingPathComponent(sanitizedVariant, isDirectory: true)
  }

  /// Creates or returns the local folder for the tokenizer files of a given `variant`.
  private func tokenizerPath(for variant: String) -> URL {
    modelPath(for: variant).appendingPathComponent("tokenizer", isDirectory: true)
  }

  // Unloads any currently loaded model (clears `whisperKit` and `currentModelName`).
  private func unloadCurrentModel() {
    whisperKit = nil
    currentModelName = nil
  }

  /// Downloads the model to a temporary folder (if it isn't already on disk),
  /// then moves it into its final folder in `modelsBaseFolder`.
  private func downloadModelIfNeeded(
    variant: String,
    progressCallback: @escaping (Progress) -> Void
  ) async throws {
    let modelFolder = modelPath(for: variant)

    // If the model folder exists but isn't a complete model, clean it up
    let isDownloaded = await isModelDownloaded(variant)
    if FileManager.default.fileExists(atPath: modelFolder.path), !isDownloaded {
      try FileManager.default.removeItem(at: modelFolder)
    }

    // If model is already fully downloaded, we're done
    if isDownloaded {
      return
    }

    modelsLogger.info("Downloading model \(variant)")

    // Create parent directories
    let parentDir = modelFolder.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

    do {
      // Download directly using the exact variant name provided
      // WhisperKit 0.15.0 changed downloader params: passing
      // "argmaxinc/whisperkit-coreml" to a parameter interpreted as a host
      // yields NSURLErrorCannotFindHost in production builds that need
      // to fetch models for the first time. Let WhisperKit use its
      // default repo/host (Hugging Face) by omitting the repo/host arg.
      let tempFolder = try await WhisperKit.download(
        variant: variant,
        downloadBase: nil,
        useBackgroundSession: false,
        progressCallback: { progress in
          progressCallback(progress)
        }
      )

      // Ensure target folder exists
      try FileManager.default.createDirectory(at: modelFolder, withIntermediateDirectories: true)

      // Move the downloaded snapshot to the final location
      try moveContents(of: tempFolder, to: modelFolder)

      modelsLogger.info("Downloaded model to \(modelFolder.path)")
    } catch {
      // Clean up any partial download if an error occurred
      FileManager.default.removeItemIfExists(at: modelFolder)

      // Rethrow the original error
      modelsLogger.error("Error downloading model \(variant): \(error.localizedDescription)")
      throw error
    }
  }

  /// Loads a local model folder via `WhisperKitConfig`, optionally reporting load progress.
  private func loadWhisperKitModel(
    _ modelName: String,
    progressCallback: @escaping (Progress) -> Void
  ) async throws {
    let loadingProgress = Progress(totalUnitCount: 100)
    loadingProgress.completedUnitCount = 0
    progressCallback(loadingProgress)

    let modelFolder = modelPath(for: modelName)
    let tokenizerFolder = tokenizerPath(for: modelName)

    // Use WhisperKit's config to load the model
    let config = WhisperKitConfig(
      model: modelName,
      modelFolder: modelFolder.path,
      tokenizerFolder: tokenizerFolder,
      // verbose: true,
      // logLevel: .debug,
      prewarm: false,
      load: true
    )

    // The initializer automatically calls `loadModels`.
    whisperKit = try await WhisperKit(config)
    currentModelName = modelName

    // Finalize load progress
    loadingProgress.completedUnitCount = 100
    progressCallback(loadingProgress)

    modelsLogger.info("Loaded WhisperKit model \(modelName)")
  }

  /// Moves all items from `sourceFolder` into `destFolder` (shallow move of directory contents).
  private func moveContents(of sourceFolder: URL, to destFolder: URL) throws {
    let fileManager = FileManager.default
    let items = try fileManager.contentsOfDirectory(atPath: sourceFolder.path)
    for item in items {
      let src = sourceFolder.appendingPathComponent(item)
      let dst = destFolder.appendingPathComponent(item)
      try fileManager.moveItem(at: src, to: dst)
    }
  }
}
