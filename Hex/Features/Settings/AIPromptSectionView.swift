import ComposableArchitecture
import HexCore
import Inject
import SwiftUI

/// Settings section for the Gemini prompt-structuring feature: enable toggle,
/// API key (Keychain-backed), model name, and an editable system prompt.
struct AIPromptSectionView: View {
	@ObserveInjection var inject
	@Bindable var store: StoreOf<SettingsFeature>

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
					Text("Rewrite each dictation into a structured coding prompt using Google Gemini, then paste the spec followed by your original transcript. Falls back to the plain transcript if Gemini is unavailable.")
						.settingsCaption()
				}
			} icon: {
				Image(systemName: "sparkles")
			}

			if store.hexSettings.geminiPromptStructuringEnabled {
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
							Button("Test Connection") {
								store.send(.testGeminiConnection)
							}
							.disabled(store.geminiAPIKey.isEmpty || store.geminiTestStatus == .testing)
							connectionStatusView
						}
						Text("Stored in your macOS login Keychain, not in the settings file.")
							.settingsCaption()
					}
				} icon: {
					Image(systemName: "key")
				}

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

				Label {
					VStack(alignment: .leading, spacing: 6) {
						HStack {
							Text("System Prompt")
							Spacer()
							Button("Reset to Default") {
								store.send(.resetGeminiSystemPrompt)
							}
							.buttonStyle(.borderless)
							.font(.caption)
						}
						TextEditor(
							text: Binding(
								get: { store.hexSettings.geminiSystemPrompt },
								set: { store.send(.setGeminiSystemPrompt($0)) }
							)
						)
						.font(.system(.caption, design: .monospaced))
						.frame(minHeight: 160)
						.overlay(
							RoundedRectangle(cornerRadius: 6)
								.stroke(Color(nsColor: .separatorColor))
						)
						Text("Sent to Gemini at temperature 0. Your transcript is appended locally after the model's output.")
							.settingsCaption()
					}
				} icon: {
					Image(systemName: "text.alignleft")
				}
			}
		} header: {
			Text("AI Prompt Structuring")
		}
		.enableInjection()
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
