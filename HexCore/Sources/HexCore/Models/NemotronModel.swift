import Foundation

/// Known NVIDIA Nemotron streaming Core ML bundles that Hex supports.
///
/// Unlike Parakeet and Whisper — which transcribe a finished audio file — these models are
/// cache-aware streaming RNNTs: audio is fed in fixed-size chunks while the user speaks and a
/// partial transcript is emitted continuously. Hex uses that partial text to drive the live
/// on-screen transcript, and the finalized transcript as the pasted result.
public enum NemotronModel: String, CaseIterable, Sendable {
	/// `nvidia/nemotron-speech-streaming-en-0.6b` — English-only, best English accuracy.
	case englishStreaming = "nemotron-streaming-en-0.6b"
	/// `nvidia/nemotron-3.5-asr-streaming-0.6b` — ~40 locales via language-ID prompt conditioning.
	case multilingualStreaming = "nemotron-3.5-streaming-multilingual-0.6b"

	/// The identifier used throughout the app (and persisted in `HexSettings.selectedModel`).
	public var identifier: String { rawValue }

	/// Whether the model only supports English transcription.
	public var isEnglishOnly: Bool {
		self == .englishStreaming
	}

	/// Short capability label for UI copy.
	public var capabilityLabel: String {
		isEnglishOnly ? "English" : "Multilingual"
	}

	/// Chunk tier, in milliseconds, used for streaming inference.
	///
	/// Both models ship several tiers (560 / 1120 / 2240 ms, plus 4480 ms for multilingual) that
	/// trade latency against throughput. We use 1120 ms — the chunk size the encoder was trained
	/// on — because the 560 ms tier emits increasingly sparse punctuation over a long continuous
	/// session (FluidInference/FluidAudio#687), and anything above 1120 ms adds latency that is
	/// noticeable in a live transcript.
	public var chunkMs: Int { 1120 }
}
