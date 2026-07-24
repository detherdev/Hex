import Foundation

/// Pure, network-free helpers for the Gemini prompt-structuring feature.
///
/// The actual URLSession call lives in the Hex app target (`GeminiClient`); this
/// namespace holds everything that can be unit-tested without hitting the network:
/// the default rewriter prompt, the request/response codecs, and the final output
/// assembly (spec + separator + transcript).
public enum GeminiPromptStructuring {
	/// Default model id. `gemini-3.5-flash-lite` is the fast, low-cost tier and is
	/// GA as of 2026. The user can override it in Settings.
	public static let defaultModel = "gemini-3.5-flash-lite"

	/// Separator inserted between the structured spec and the appended raw transcript.
	/// The transcript is appended locally — Gemini is never asked to echo it back.
	public static let transcriptSeparator = "\n\n---\nOriginal transcript:\n"

	/// The default rewriter system prompt. Editable by the user in Settings.
	public static let defaultSystemPrompt = """
	RULES
	1. Preserve all technical content verbatim: file names, paths, function/variable names, commands, error messages, version numbers, and code snippets. Do not rephrase them.
	2. Preserve uncertainty. "Maybe", "consider", "I think" stay tentative. Never upgrade a suggestion into a directive.
	3. Remove only: filler words, repetition, false starts, and abandoned thoughts. If the speaker corrects themselves, keep only the corrected version.
	4. If statements contradict, keep the later one and note the conflict under Open Questions.
	5. If a word looks like a voice-transcription error (e.g. a misheard library or tool name), do NOT fix it. Mark it with [?] and list it under Open Questions.
	6. Never invent requirements, file names, constraints, or acceptance criteria that were not stated.
	7. If the input contains multiple distinct tasks, number them under Goal in the order given.
	8. Omit any section with no content.
	9. Output only the rewritten prompt below. No preamble, no commentary.

	OUTPUT FORMAT

	## Goal
	One or two sentences stating what the user wants done.

	## Context
	Background the user gave: current behavior, what they tried, why this matters.

	## Requirements
	- Concrete asks, in the user's own technical wording.

	## Constraints
	- Things to avoid, limits, stated preferences.

	## Files / Areas Mentioned
	- Paths, modules, functions referenced.

	## Done When
	- Acceptance criteria, only if stated or clearly implied.

	## Open Questions
	- Ambiguities, contradictions, possible transcription errors [?], and decisions left open.
	"""

	/// Assemble the final text pasted into the target app: the structured spec, a
	/// separator, then the (already post-processed) transcript. If either side is
	/// empty, the non-empty side is returned on its own.
	public static func assemble(spec: String, transcript: String) -> String {
		let trimmedSpec = spec.trimmingCharacters(in: .whitespacesAndNewlines)
		let trimmedTranscript = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmedSpec.isEmpty else { return trimmedTranscript }
		guard !trimmedTranscript.isEmpty else { return trimmedSpec }
		return trimmedSpec + transcriptSeparator + trimmedTranscript
	}

	// MARK: - Request

	/// Body for `POST …/models/{model}:generateContent`.
	public struct GenerateContentRequest: Encodable, Equatable, Sendable {
		public struct Part: Encodable, Equatable, Sendable {
			public let text: String
		}

		public struct Content: Encodable, Equatable, Sendable {
			public let role: String?
			public let parts: [Part]
		}

		public struct SystemInstruction: Encodable, Equatable, Sendable {
			public let parts: [Part]
		}

		public struct GenerationConfig: Encodable, Equatable, Sendable {
			public let temperature: Double
		}

		public let systemInstruction: SystemInstruction
		public let contents: [Content]
		public let generationConfig: GenerationConfig

		enum CodingKeys: String, CodingKey {
			case systemInstruction = "system_instruction"
			case contents
			case generationConfig
		}
	}

	/// Build a temperature-0 request that sends `systemPrompt` as the system
	/// instruction and `transcript` as the sole user turn.
	public static func makeRequest(
		systemPrompt: String,
		transcript: String,
		temperature: Double = 0
	) -> GenerateContentRequest {
		GenerateContentRequest(
			systemInstruction: .init(parts: [.init(text: systemPrompt)]),
			contents: [.init(role: "user", parts: [.init(text: transcript)])],
			generationConfig: .init(temperature: temperature)
		)
	}

	// MARK: - Response

	public struct GenerateContentResponse: Decodable, Sendable {
		public struct Candidate: Decodable, Sendable {
			public struct Content: Decodable, Sendable {
				public struct Part: Decodable, Sendable {
					public let text: String?
				}

				public let parts: [Part]?
			}

			public let content: Content?
			public let finishReason: String?
		}

		public struct PromptFeedback: Decodable, Sendable {
			public let blockReason: String?
		}

		public let candidates: [Candidate]?
		public let promptFeedback: PromptFeedback?
	}

	public enum ResponseError: Error, Equatable {
		/// The prompt was blocked by Gemini's safety filters.
		case blocked(String)
		/// The response decoded but contained no usable text.
		case empty
	}

	/// Extract the model's text from a `generateContent` response body, joining all
	/// text parts of the first candidate. Throws if the prompt was blocked or the
	/// response contained no text.
	public static func extractText(from data: Data) throws -> String {
		let response = try JSONDecoder().decode(GenerateContentResponse.self, from: data)
		if let blockReason = response.promptFeedback?.blockReason, !blockReason.isEmpty {
			throw ResponseError.blocked(blockReason)
		}
		let text = (response.candidates?.first?.content?.parts ?? [])
			.compactMap(\.text)
			.joined()
			.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !text.isEmpty else { throw ResponseError.empty }
		return text
	}
}
