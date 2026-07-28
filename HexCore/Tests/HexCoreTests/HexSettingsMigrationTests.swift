import XCTest
@testable import HexCore

final class HexSettingsMigrationTests: XCTestCase {
	func testV1FixtureMigratesToCurrentDefaults() throws {
		let data = try loadFixture(named: "v1")
		let decoded = try JSONDecoder().decode(HexSettings.self, from: data)

		XCTAssertEqual(decoded.recordingAudioBehavior, .pauseMedia, "Legacy pauseMediaOnRecord bool should map to pauseMedia behavior")
		XCTAssertEqual(decoded.soundEffectsEnabled, false)
		XCTAssertEqual(decoded.soundEffectsVolume, HexSettings.baseSoundEffectsVolume)
		XCTAssertEqual(decoded.openOnLogin, true)
		XCTAssertEqual(decoded.showDockIcon, false)
		XCTAssertEqual(decoded.selectedModel, "whisper-large-v3")
		XCTAssertEqual(decoded.useClipboardPaste, false)
		XCTAssertEqual(decoded.preventSystemSleep, true)
		XCTAssertEqual(decoded.useLiveTranscription, false, "Key absent in v1 fixture should migrate to default false")
		XCTAssertEqual(decoded.notchDisplayMode, .liveText, "Key absent in v1 fixture should migrate to the default notch display")
		XCTAssertEqual(decoded.minimumKeyTime, 0.25)
		XCTAssertEqual(decoded.copyToClipboard, true)
		XCTAssertTrue(decoded.superFastModeEnabled)
		XCTAssertEqual(decoded.useDoubleTapOnly, true)
		XCTAssertEqual(decoded.doubleTapLockEnabled, true)
		XCTAssertEqual(decoded.outputLanguage, "en")
		XCTAssertEqual(decoded.selectedMicrophoneID, "builtin:mic")
		XCTAssertEqual(decoded.saveTranscriptionHistory, false)
		XCTAssertEqual(decoded.maxHistoryEntries, 10)
		XCTAssertEqual(decoded.hasCompletedModelBootstrap, true)
		XCTAssertEqual(decoded.hasCompletedStorageMigration, true)
		XCTAssertFalse(decoded.lowercaseTranscripts)
		XCTAssertFalse(decoded.removePunctuation)
	}

	func testEncodeDecodeRoundTripPreservesDefaults() throws {
		let settings = HexSettings()
		let data = try JSONEncoder().encode(settings)
		let decoded = try JSONDecoder().decode(HexSettings.self, from: data)
		XCTAssertEqual(decoded, settings)
	}

	func testNewSettingsEnableSuperFastModeByDefault() {
		XCTAssertTrue(HexSettings().superFastModeEnabled)
	}

	func testGeminiSettingsDefaults() {
		let settings = HexSettings()
		XCTAssertFalse(settings.geminiPromptStructuringEnabled)
		XCTAssertEqual(settings.geminiModel, GeminiPromptStructuring.defaultModel)
		XCTAssertEqual(settings.geminiSystemPrompt, GeminiPromptStructuring.defaultSystemPrompt)
	}

	func testDecodingLegacySettingsWithoutGeminiFieldsUsesDefaults() throws {
		// An older settings blob that predates the Gemini feature must decode cleanly.
		let payload = "{\"soundEffectsEnabled\":true}"
		let data = try XCTUnwrap(payload.data(using: .utf8))
		let decoded = try JSONDecoder().decode(HexSettings.self, from: data)

		XCTAssertFalse(decoded.geminiPromptStructuringEnabled)
		XCTAssertEqual(decoded.geminiModel, GeminiPromptStructuring.defaultModel)
		XCTAssertEqual(decoded.geminiSystemPrompt, GeminiPromptStructuring.defaultSystemPrompt)
	}

	func testGeminiSettingsRoundTrip() throws {
		let settings = HexSettings(
			geminiPromptStructuringEnabled: true,
			geminiModel: "gemini-3.5-flash-lite",
			geminiSystemPrompt: "custom prompt"
		)
		let data = try JSONEncoder().encode(settings)
		let decoded = try JSONDecoder().decode(HexSettings.self, from: data)

		XCTAssertTrue(decoded.geminiPromptStructuringEnabled)
		XCTAssertEqual(decoded.geminiModel, "gemini-3.5-flash-lite")
		XCTAssertEqual(decoded.geminiSystemPrompt, "custom prompt")
		XCTAssertEqual(decoded, settings)
	}

	func testLegacyCustomPromptMigratesIntoCodingProfile() throws {
		// A pre-profiles record: a custom single prompt, no profiles, no migration flag.
		let payload = "{\"geminiSystemPrompt\":\"MY CUSTOM PROMPT\"}"
		let data = try XCTUnwrap(payload.data(using: .utf8))
		let decoded = try JSONDecoder().decode(HexSettings.self, from: data)

		let coding = decoded.geminiProfiles.first { $0.id == GeminiPromptStructuring.codingProfileID }
		XCTAssertEqual(coding?.prompt, "MY CUSTOM PROMPT", "Legacy custom prompt should migrate into the Coding profile")
		XCTAssertEqual(decoded.activeGeminiProfile?.prompt, "MY CUSTOM PROMPT")
		XCTAssertTrue(decoded.hasMigratedGeminiProfiles)
	}

	func testDefaultRecordDoesNotAlterCodingProfile() throws {
		// A fresh install must keep the Coding template unchanged and mark migration done.
		let decoded = HexSettings()
		let coding = decoded.geminiProfiles.first { $0.id == GeminiPromptStructuring.codingProfileID }
		XCTAssertEqual(coding?.prompt, GeminiPromptStructuring.defaultSystemPrompt)
		XCTAssertTrue(decoded.hasMigratedGeminiProfiles)
		XCTAssertEqual(decoded.selectedGeminiProfileID, GeminiPromptStructuring.codingProfileID)
	}

	func testNotchDisplayModeRoundTrips() throws {
		let settings = HexSettings(notchDisplayMode: .waveform)
		let data = try JSONEncoder().encode(settings)
		let decoded = try JSONDecoder().decode(HexSettings.self, from: data)

		XCTAssertEqual(decoded.notchDisplayMode, .waveform)
	}

	func testNemotronIdentifiersAreStable() {
		// These strings are persisted in `selectedModel`, so changing them would silently
		// deselect a user's model on upgrade.
		XCTAssertEqual(NemotronModel.englishStreaming.identifier, "nemotron-streaming-en-0.6b")
		XCTAssertEqual(
			NemotronModel.multilingualStreaming.identifier,
			"nemotron-3.5-streaming-multilingual-0.6b"
		)
		XCTAssertTrue(NemotronModel.englishStreaming.isEnglishOnly)
		XCTAssertFalse(NemotronModel.multilingualStreaming.isEnglishOnly)
	}

	func testInitNormalizesDoubleTapOnlyWhenLockDisabled() {
		let settings = HexSettings(useDoubleTapOnly: true, doubleTapLockEnabled: false)

		XCTAssertFalse(settings.useDoubleTapOnly)
		XCTAssertFalse(settings.doubleTapLockEnabled)
	}

	func testDecodeNormalizesDoubleTapOnlyWhenLockDisabled() throws {
		let payload = "{\"useDoubleTapOnly\":true,\"doubleTapLockEnabled\":false}"
		guard let data = payload.data(using: .utf8) else {
			XCTFail("Failed to encode JSON payload")
			return
		}

		let decoded = try JSONDecoder().decode(HexSettings.self, from: data)

		XCTAssertFalse(decoded.useDoubleTapOnly)
		XCTAssertFalse(decoded.doubleTapLockEnabled)
	}

	func testEncodeDecodeRoundTripPreservesNormalizedDoubleTapValues() throws {
		let settings = HexSettings(useDoubleTapOnly: true, doubleTapLockEnabled: false)
		let data = try JSONEncoder().encode(settings)
		let decoded = try JSONDecoder().decode(HexSettings.self, from: data)

		XCTAssertFalse(settings.useDoubleTapOnly)
		XCTAssertFalse(decoded.useDoubleTapOnly)
		XCTAssertEqual(decoded, settings)
	}

	private func loadFixture(named name: String) throws -> Data {
		guard let url = Bundle.module.url(
			forResource: name,
			withExtension: "json",
			subdirectory: "Fixtures/HexSettings"
		) else {
			XCTFail("Missing fixture \(name).json")
			throw NSError(domain: "Fixture", code: 0)
		}
		return try Data(contentsOf: url)
	}
}
