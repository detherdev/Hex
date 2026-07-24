import ComposableArchitecture
import HexCore
import Inject
import SwiftUI

/// Settings section for the Gemini prompt-structuring feature: enable toggle, Keychain-backed API
/// key, model, temperature, and a set of editable rewrite profiles (coding, email, notes, …).
struct AIPromptSectionView: View {
	@ObserveInjection var inject
	@Bindable var store: StoreOf<SettingsFeature>

	private var selectedProfileID: UUID {
		store.hexSettings.selectedGeminiProfileID
			?? store.hexSettings.geminiProfiles.first?.id
			?? GeminiPromptStructuring.codingProfileID
	}

	private var isBuiltInSelected: Bool {
		GeminiPromptStructuring.templatePrompt(for: selectedProfileID) != nil
	}

	var body: some View {
		Section {
			Label {
				VStack(alignment: .leading, spacing: 4) {
					Toggle(
						"Structure Prompts with Gemini",
						isOn: Binding(
							get: { store.hexSettings.geminiPromptStructuringEnabled },
							set: { store.send(.setGeminiPromptStructuringEnabled($0)) }
						)
					)
					Text("Rewrite each dictation with Google Gemini using the selected profile, then paste the result. Falls back to the plain transcript if Gemini is unavailable.")
						.settingsCaption()
				}
			} icon: {
				Image(systemName: "sparkles")
			}

			if store.hexSettings.geminiPromptStructuringEnabled {
				apiKeyRow
				modelRow
				temperatureRow
				profileRow
			}
		} header: {
			Text("AI Prompt Structuring")
		}
		.enableInjection()
	}

	// MARK: - Rows

	private var apiKeyRow: some View {
		Label {
			VStack(alignment: .leading, spacing: 4) {
				Text("Gemini API Key")
				SecureField(
					"AI Studio API key",
					text: Binding(
						get: { store.geminiAPIKey },
						set: { store.send(.setGeminiAPIKey($0)) }
					)
				)
				.textFieldStyle(.roundedBorder)
				HStack(spacing: 8) {
					Button("Test Connection") { store.send(.testGeminiConnection) }
						.disabled(store.geminiAPIKey.isEmpty || store.geminiTestStatus == .testing)
					connectionStatusView
				}
				Text("Stored in your macOS login Keychain, not in the settings file.")
					.settingsCaption()
			}
		} icon: {
			Image(systemName: "key")
		}
	}

	private var modelRow: some View {
		Label {
			VStack(alignment: .leading, spacing: 4) {
				Text("Model")
				TextField(
					GeminiPromptStructuring.defaultModel,
					text: Binding(
						get: { store.hexSettings.geminiModel },
						set: { store.send(.setGeminiModel($0)) }
					)
				)
				.textFieldStyle(.roundedBorder)
				.autocorrectionDisabled()
			}
		} icon: {
			Image(systemName: "cpu")
		}
	}

	private var temperatureRow: some View {
		Label {
			VStack(alignment: .leading, spacing: 4) {
				HStack(spacing: 8) {
					Text("Temperature")
					TextField(
						"0.0",
						value: Binding(
							get: { store.hexSettings.geminiTemperature },
							set: { store.send(.setGeminiTemperature($0)) }
						),
						format: .number.precision(.fractionLength(0 ... 2))
					)
					.frame(width: 56)
					.textFieldStyle(.roundedBorder)
					Slider(
						value: Binding(
							get: { store.hexSettings.geminiTemperature },
							set: { store.send(.setGeminiTemperature($0)) }
						),
						in: 0 ... 2,
						step: 0.05
					)
				}
				Text("0 is deterministic; higher is more creative. Gemini allows 0–2.")
					.settingsCaption()
			}
		} icon: {
			Image(systemName: "thermometer.medium")
		}
	}

	private var profileRow: some View {
		Label {
			VStack(alignment: .leading, spacing: 8) {
				HStack(spacing: 8) {
					Picker(
						"Profile",
						selection: Binding(
							get: { selectedProfileID },
							set: { store.send(.selectGeminiProfile($0)) }
						)
					) {
						ForEach(store.hexSettings.geminiProfiles) { profile in
							Text(profile.name.isEmpty ? "Untitled" : profile.name).tag(profile.id)
						}
					}
					.labelsHidden()

					Button { store.send(.addGeminiProfile) } label: {
						Image(systemName: "plus")
					}
					.help("Add a new profile")

					Button(role: .destructive) {
						store.send(.deleteGeminiProfile(selectedProfileID))
					} label: {
						Image(systemName: "trash")
					}
					.disabled(store.hexSettings.geminiProfiles.count <= 1)
					.help("Delete this profile")
				}

				TextField(
					"Profile name",
					text: Binding(
						get: { store.hexSettings.activeGeminiProfile?.name ?? "" },
						set: { store.send(.setGeminiProfileName($0)) }
					)
				)
				.textFieldStyle(.roundedBorder)

				Toggle(
					"Append original transcript after the result",
					isOn: Binding(
						get: { store.hexSettings.activeGeminiProfile?.appendTranscript ?? false },
						set: { store.send(.setGeminiProfileAppendTranscript($0)) }
					)
				)
				.toggleStyle(.checkbox)

				HStack {
					Text("System Prompt")
					Spacer()
					if isBuiltInSelected {
						Button("Reset to Template") { store.send(.resetGeminiProfilePrompt) }
							.buttonStyle(.borderless)
							.font(.caption)
					}
				}
				TextEditor(
					text: Binding(
						get: { store.hexSettings.activeGeminiProfile?.prompt ?? "" },
						set: { store.send(.setGeminiProfilePrompt($0)) }
					)
				)
				.font(.system(.caption, design: .monospaced))
				.frame(minHeight: 150)
				.overlay(
					RoundedRectangle(cornerRadius: 6)
						.stroke(Color(nsColor: .separatorColor))
				)
				Text("Sent to Gemini as the system instruction. \(store.hexSettings.activeGeminiProfile?.appendTranscript == true ? "Your original transcript is appended after the model's output." : "Only the model's output is pasted.")")
					.settingsCaption()
			}
		} icon: {
			Image(systemName: "text.alignleft")
		}
	}

	@ViewBuilder
	private var connectionStatusView: some View {
		switch store.geminiTestStatus {
		case .idle:
			EmptyView()
		case .testing:
			ProgressView()
				.controlSize(.small)
		case .succeeded:
			Label("Connected", systemImage: "checkmark.circle.fill")
				.foregroundStyle(.green)
				.font(.caption)
		case let .failed(message):
			Label(message, systemImage: "xmark.circle.fill")
				.foregroundStyle(.red)
				.font(.caption)
				.lineLimit(2)
		}
	}
}
