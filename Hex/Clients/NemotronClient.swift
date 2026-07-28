import AVFoundation
import Foundation
import HexCore

#if canImport(FluidAudio)
import FluidAudio

/// Streaming ASR backed by NVIDIA Nemotron, wrapping FluidAudio's two managers
/// (`StreamingNemotronAsrManager` for English, `StreamingNemotronMultilingualAsrManager` for
/// Nemotron 3.5) behind a single interface.
///
/// Unlike `ParakeetClient`, which transcribes a finished file, these models consume audio while
/// the user is still speaking: `startSession` opens a stream of partial transcripts, `append`
/// feeds 16 kHz mono buffers straight from the capture engine, and `finishSession` returns the
/// finalized transcript that Hex pastes.
actor NemotronClient {
	private var english: StreamingNemotronAsrManager?
	private var multilingual: StreamingNemotronMultilingualAsrManager?
	private var loadedVariant: NemotronModel?
	private var sessionContinuation: AsyncStream<String>.Continuation?
	private var didReceiveAudio = false
	private let logger = HexLog.nemotron

	/// Language key that routes the multilingual repo to its full-vocab ship.
	///
	/// The repo also ships a `latin/` build with a vocabulary pruned to en/es/fr/it/pt/de. We
	/// always take the full-vocab build so a single ~660MB download covers every supported
	/// locale — switching the output language then only changes the prompt, never the bytes on
	/// disk. `languageDirectory(for:)` maps anything non-Latin-script (including "auto") here.
	private static let fullVocabLanguageKey = "auto"

	// MARK: - Availability

	func isModelAvailable(_ modelName: String) async -> Bool {
		guard let variant = NemotronModel(rawValue: modelName) else {
			logger.error("Unknown Nemotron variant requested: \(modelName)")
			return false
		}
		if loadedVariant == variant { return true }
		let marker = variantDirectory(variant).appendingPathComponent("metadata.json")
		let exists = FileManager.default.fileExists(atPath: marker.path)
		logger.debug("Nemotron available? \(exists) variant=\(variant.identifier)")
		return exists
	}

	// MARK: - Loading

	func ensureLoaded(
		modelName: String,
		language: String?,
		progress: @escaping (Progress) -> Void
	) async throws {
		guard let variant = NemotronModel(rawValue: modelName) else {
			throw NSError(
				domain: "Nemotron",
				code: -4,
				userInfo: [NSLocalizedDescriptionKey: "Unsupported Nemotron variant: \(modelName)"]
			)
		}
		if loadedVariant == variant {
			// Prompt conditioning is cheap and language may have changed since the last load.
			if variant == .multilingualStreaming {
				await multilingual?.setLanguage(language)
			}
			return
		}
		unload()

		let t0 = Date()
		logger.notice("Starting Nemotron load variant=\(variant.identifier) chunkMs=\(variant.chunkMs)")
		let overall = Progress(totalUnitCount: 100)
		overall.completedUnitCount = 1
		progress(overall)

		// Downloads dominate the wall clock, so map them onto 0–95% and reserve the tail for load.
		let onDownload: DownloadUtils.ProgressHandler = { update in
			overall.completedUnitCount = Int64(max(1, min(95, update.fractionCompleted * 95)))
			progress(overall)
		}

		switch variant {
		case .englishStreaming:
			let manager = StreamingNemotronAsrManager(requestedChunkSize: variant.chunkSize)
			// Downloads only when the cache is cold, then loads from it.
			try await manager.loadModels(progressHandler: onDownload)
			english = manager

		case .multilingualStreaming:
			let shared = try await StreamingNemotronMultilingualAsrManager.downloadAndPreloadShared(
				languageCode: Self.fullVocabLanguageKey,
				chunkMs: variant.chunkMs,
				progressHandler: onDownload
			)
			let manager = StreamingNemotronMultilingualAsrManager()
			try await manager.loadFromShared(shared)
			await manager.setLanguage(language)
			multilingual = manager
		}

		loadedVariant = variant
		overall.completedUnitCount = 100
		progress(overall)
		logger.notice(
			"Nemotron ensureLoaded completed in \(String(format: "%.2f", Date().timeIntervalSince(t0)))s"
		)
	}

	// MARK: - Streaming session

	/// Begins a fresh utterance and returns a stream of partial transcripts.
	///
	/// The model must already be loaded via `ensureLoaded`. Each element is the full partial
	/// transcript so far (not a delta), so the UI can render it directly.
	func startSession(modelName: String) async throws -> AsyncStream<String> {
		guard let variant = NemotronModel(rawValue: modelName), loadedVariant == variant else {
			throw NSError(
				domain: "Nemotron",
				code: -1,
				userInfo: [NSLocalizedDescriptionKey: "Nemotron not initialized for \(modelName)"]
			)
		}

		// Drop any previous session's state so tokens don't bleed across utterances.
		await resetManagers()

		let (stream, continuation) = AsyncStream<String>.makeStream(
			// Partials arrive faster than SwiftUI needs them; only the newest matters.
			bufferingPolicy: .bufferingNewest(1)
		)
		sessionContinuation = continuation

		let callback: @Sendable (String) -> Void = { partial in
			continuation.yield(partial)
		}
		switch variant {
		case .englishStreaming: await english?.setPartialCallback(callback)
		case .multilingualStreaming: await multilingual?.setPartialCallback(callback)
		}

		logger.notice("Nemotron session started variant=\(variant.identifier)")
		return stream
	}

	/// Feeds one capture buffer to the model. Safe to call at tap cadence.
	func append(_ buffer: AVAudioPCMBuffer) async throws {
		switch loadedVariant {
		case .englishStreaming: _ = try await english?.process(audioBuffer: buffer)
		case .multilingualStreaming: _ = try await multilingual?.process(audioBuffer: buffer)
		case nil: return
		}
		didReceiveAudio = true
	}

	/// Applies the user's output language to the multilingual model's prompt conditioning.
	/// No-op for the English model, which has no language prompt.
	func ensureLanguage(_ language: String?) async {
		guard loadedVariant == .multilingualStreaming else { return }
		await multilingual?.setLanguage(language)
	}

	/// Whether the current session has been fed any audio.
	///
	/// False after a recording that used the `AVAudioRecorder` fallback backend, which writes
	/// straight to disk and never publishes capture buffers.
	var hasReceivedAudio: Bool { didReceiveAudio }

	/// Transcribes a finished recording through the same streaming pipeline.
	///
	/// Used when no live audio reached the model, so a Nemotron selection still produces a
	/// transcript instead of silently pasting nothing.
	func transcribeFile(_ url: URL) async throws -> String {
		guard loadedVariant != nil else {
			throw NSError(
				domain: "Nemotron",
				code: -1,
				userInfo: [NSLocalizedDescriptionKey: "Nemotron not initialized"]
			)
		}
		await resetManagers()

		let file = try AVAudioFile(forReading: url)
		guard file.length > 0,
		      let buffer = AVAudioPCMBuffer(
		      	pcmFormat: file.processingFormat,
		      	frameCapacity: AVAudioFrameCount(file.length)
		      )
		else { return "" }
		try file.read(into: buffer)

		logger.notice("Nemotron file fallback transcribing \(url.lastPathComponent)")
		try await append(buffer)
		return try await finishSession()
	}

	/// Flushes buffered audio and returns the finalized transcript for this utterance.
	func finishSession() async throws -> String {
		defer {
			sessionContinuation?.finish()
			sessionContinuation = nil
		}
		let text: String
		switch loadedVariant {
		case .englishStreaming: text = try await english?.finish() ?? ""
		case .multilingualStreaming: text = try await multilingual?.finish() ?? ""
		case nil: text = ""
		}
		logger.info("Nemotron session finished text length \(text.count)")
		return text
	}

	/// Abandons the in-flight utterance without producing a transcript.
	func cancelSession() async {
		sessionContinuation?.finish()
		sessionContinuation = nil
		await resetManagers()
		logger.notice("Nemotron session cancelled")
	}

	// MARK: - Deletion

	/// Releases the resident models. Called when the user switches to a non-Nemotron model so a
	/// ~600MB encoder doesn't stay in memory behind an unrelated selection.
	func unloadModels() {
		guard loadedVariant != nil else { return }
		logger.notice("Releasing Nemotron models")
		unload()
	}

	func deleteCaches(modelName: String) async throws {
		guard let variant = NemotronModel(rawValue: modelName) else { return }
		let dir = variantDirectory(variant)
		if FileManager.default.fileExists(atPath: dir.path) {
			try? FileManager.default.removeItem(at: dir)
		}
		if loadedVariant == variant { unload() }
	}

	// MARK: - Private helpers

	private func resetManagers() async {
		await english?.reset()
		await multilingual?.reset()
		didReceiveAudio = false
	}

	private func unload() {
		english = nil
		multilingual = nil
		loadedVariant = nil
		sessionContinuation?.finish()
		sessionContinuation = nil
	}

	/// Local cache directory FluidAudio uses for a variant, mirroring its own path construction
	/// (`<Application Support>/FluidAudio/Models/<repo folder>[/<language>/<chunk>ms]`).
	private func variantDirectory(_ variant: NemotronModel) -> URL {
		let base = FileManager.default
			.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
			.appendingPathComponent("FluidAudio", isDirectory: true)
			.appendingPathComponent("Models", isDirectory: true)

		switch variant {
		case .englishStreaming:
			return base.appendingPathComponent(variant.chunkSize.repo.folderName, isDirectory: true)
		case .multilingualStreaming:
			let languageDir = StreamingNemotronMultilingualAsrManager
				.languageDirectory(for: Self.fullVocabLanguageKey)
			return base
				.appendingPathComponent(Repo.nemotronMultilingual.folderName, isDirectory: true)
				.appendingPathComponent(languageDir, isDirectory: true)
				.appendingPathComponent("\(variant.chunkMs)ms", isDirectory: true)
		}
	}
}

private extension NemotronModel {
	var chunkSize: NemotronChunkSize {
		switch chunkMs {
		case 560: return .ms560
		case 2240: return .ms2240
		default: return .ms1120
		}
	}
}

#else

actor NemotronClient {
	func isModelAvailable(_ modelName: String) async -> Bool { false }
	func ensureLoaded(modelName: String, language: String?, progress: @escaping (Progress) -> Void) async throws {
		throw NSError(
			domain: "Nemotron",
			code: -2,
			userInfo: [
				NSLocalizedDescriptionKey: "Nemotron support not linked. Add Swift Package: https://github.com/FluidInference/FluidAudio.git and link FluidAudio to Hex."
			]
		)
	}
	func startSession(modelName: String) async throws -> AsyncStream<String> {
		throw NSError(domain: "Nemotron", code: -3, userInfo: [NSLocalizedDescriptionKey: "Nemotron not available"])
	}
	func append(_ buffer: AVAudioPCMBuffer) async throws {}
	func ensureLanguage(_ language: String?) async {}
	func unloadModels() {}
	var hasReceivedAudio: Bool { false }
	func transcribeFile(_ url: URL) async throws -> String { "" }
	func finishSession() async throws -> String { "" }
	func cancelSession() async {}
	func deleteCaches(modelName: String) async throws {}
}

#endif
