//
//  GeminiClient.swift
//  Hex
//
//  Sends a transcript to the Google Gemini `generateContent` REST API and returns
//  a structured coding prompt ("spec"). Request encoding and response parsing live
//  in HexCore (`GeminiPromptStructuring`) so they can be unit-tested; this client
//  only owns the URLSession call and error handling.
//

import Dependencies
import DependenciesMacros
import Foundation
import HexCore

private let geminiLogger = HexLog.gemini

@DependencyClient
struct GeminiClient {
	/// Rewrites `transcript` into a structured spec using `model` at the given temperature.
	/// Throws on cancellation, network/HTTP failures, safety blocks, or an empty
	/// response so the caller can fall back to pasting the raw transcript.
	var structurePrompt: @Sendable (
		_ transcript: String,
		_ apiKey: String,
		_ model: String,
		_ systemPrompt: String,
		_ temperature: Double
	) async throws -> String
}

extension GeminiClient {
	/// Keychain account under which the Gemini API key is stored.
	static let apiKeyAccount = "gemini-api-key"
}

enum GeminiClientError: LocalizedError {
	case invalidModel(String)
	case notHTTP
	case http(status: Int, body: String)

	var errorDescription: String? {
		switch self {
		case let .invalidModel(model):
			return "Invalid Gemini model name: \(model)"
		case .notHTTP:
			return "Gemini returned a non-HTTP response."
		case let .http(status, body):
			let detail = body.isEmpty ? "" : " \(body)"
			return "Gemini request failed (HTTP \(status)).\(detail)"
		}
	}
}

extension GeminiClient: DependencyKey {
	static var liveValue: Self {
		.init(
			structurePrompt: { transcript, apiKey, model, systemPrompt, temperature in
				let modelID = model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
					? GeminiPromptStructuring.defaultModel
					: model.trimmingCharacters(in: .whitespacesAndNewlines)

				guard let url = URL(
					string: "https://generativelanguage.googleapis.com/v1beta/models/\(modelID):generateContent"
				) else {
					throw GeminiClientError.invalidModel(modelID)
				}

				var request = URLRequest(url: url)
				request.httpMethod = "POST"
				request.timeoutInterval = 30
				request.setValue("application/json", forHTTPHeaderField: "Content-Type")
				// Send the key via header rather than a query param to keep it out of URLs/logs.
				request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
				request.httpBody = try JSONEncoder().encode(
					GeminiPromptStructuring.makeRequest(systemPrompt: systemPrompt, transcript: transcript, temperature: temperature)
				)

				geminiLogger.info("Structuring transcript via Gemini model \(modelID, privacy: .public)")
				let (data, response) = try await URLSession.shared.data(for: request)
				try Task.checkCancellation()

				guard let http = response as? HTTPURLResponse else {
					throw GeminiClientError.notHTTP
				}
				guard (200 ... 299).contains(http.statusCode) else {
					let body = String(data: data, encoding: .utf8) ?? ""
					geminiLogger.error("Gemini HTTP \(http.statusCode): \(body, privacy: .public)")
					throw GeminiClientError.http(status: http.statusCode, body: body)
				}

				let spec = try GeminiPromptStructuring.extractText(from: data)
				geminiLogger.info("Gemini returned structured spec (\(spec.count) chars)")
				return spec
			}
		)
	}
}

extension DependencyValues {
	var gemini: GeminiClient {
		get { self[GeminiClient.self] }
		set { self[GeminiClient.self] = newValue }
	}
}
