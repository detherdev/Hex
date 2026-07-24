import XCTest
@testable import HexCore

final class GeminiPromptStructuringTests: XCTestCase {
	// MARK: - assemble

	func testAssembleJoinsSpecSeparatorAndTranscript() {
		let result = GeminiPromptStructuring.assemble(spec: "## Goal\nDo the thing", transcript: "do the thing please")
		XCTAssertEqual(result, "## Goal\nDo the thing\n\n---\nOriginal transcript:\ndo the thing please")
	}

	func testAssembleTrimsBothSides() {
		let result = GeminiPromptStructuring.assemble(spec: "  spec  \n", transcript: "\n transcript \n")
		XCTAssertEqual(result, "spec\n\n---\nOriginal transcript:\ntranscript")
	}

	func testAssembleFallsBackToTranscriptWhenSpecEmpty() {
		XCTAssertEqual(GeminiPromptStructuring.assemble(spec: "   ", transcript: "just this"), "just this")
	}

	func testAssembleFallsBackToSpecWhenTranscriptEmpty() {
		XCTAssertEqual(GeminiPromptStructuring.assemble(spec: "only spec", transcript: "  "), "only spec")
	}

	// MARK: - request encoding

	func testMakeRequestEncodesTemperatureZeroAndSnakeCaseSystemInstruction() throws {
		let request = GeminiPromptStructuring.makeRequest(systemPrompt: "RULES...", transcript: "hello world")
		let data = try JSONEncoder().encode(request)
		let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

		// System instruction uses the snake_case REST key.
		let systemInstruction = try XCTUnwrap(json["system_instruction"] as? [String: Any])
		let systemParts = try XCTUnwrap(systemInstruction["parts"] as? [[String: Any]])
		XCTAssertEqual(systemParts.first?["text"] as? String, "RULES...")

		// User turn.
		let contents = try XCTUnwrap(json["contents"] as? [[String: Any]])
		XCTAssertEqual(contents.first?["role"] as? String, "user")
		let userParts = try XCTUnwrap(contents.first?["parts"] as? [[String: Any]])
		XCTAssertEqual(userParts.first?["text"] as? String, "hello world")

		// Temperature 0 (deterministic).
		let generationConfig = try XCTUnwrap(json["generationConfig"] as? [String: Any])
		XCTAssertEqual(generationConfig["temperature"] as? Double, 0)
	}

	// MARK: - response parsing

	func testExtractTextJoinsPartsOfFirstCandidate() throws {
		let body = """
		{"candidates":[{"content":{"parts":[{"text":"## Goal\\n"},{"text":"Do it"}]},"finishReason":"STOP"}]}
		"""
		let text = try GeminiPromptStructuring.extractText(from: Data(body.utf8))
		XCTAssertEqual(text, "## Goal\nDo it")
	}

	func testExtractTextThrowsOnBlockedPrompt() {
		let body = #"{"promptFeedback":{"blockReason":"SAFETY"}}"#
		XCTAssertThrowsError(try GeminiPromptStructuring.extractText(from: Data(body.utf8))) { error in
			XCTAssertEqual(error as? GeminiPromptStructuring.ResponseError, .blocked("SAFETY"))
		}
	}

	func testExtractTextThrowsOnEmptyCandidates() {
		let body = #"{"candidates":[]}"#
		XCTAssertThrowsError(try GeminiPromptStructuring.extractText(from: Data(body.utf8))) { error in
			XCTAssertEqual(error as? GeminiPromptStructuring.ResponseError, .empty)
		}
	}

	func testExtractTextThrowsWhenPartsAreWhitespaceOnly() {
		let body = #"{"candidates":[{"content":{"parts":[{"text":"   \n"}]}}]}"#
		XCTAssertThrowsError(try GeminiPromptStructuring.extractText(from: Data(body.utf8))) { error in
			XCTAssertEqual(error as? GeminiPromptStructuring.ResponseError, .empty)
		}
	}

	// MARK: - defaults

	func testDefaultModelIsFlashLite() {
		XCTAssertEqual(GeminiPromptStructuring.defaultModel, "gemini-3.5-flash-lite")
	}

	func testDefaultSystemPromptContainsOutputFormat() {
		XCTAssertTrue(GeminiPromptStructuring.defaultSystemPrompt.contains("OUTPUT FORMAT"))
		XCTAssertTrue(GeminiPromptStructuring.defaultSystemPrompt.contains("## Open Questions"))
	}
}
