import Foundation

/// A named Gemini rewrite "profile": a system prompt tuned for a particular use case
/// (coding, email, notes, …). Users pick the active profile in Settings and can add,
/// rename, edit, or delete their own.
public struct GeminiPromptProfile: Codable, Equatable, Identifiable, Sendable {
	public var id: UUID
	public var name: String
	public var prompt: String
	/// When true, the user's original transcript is appended after the model's output
	/// (useful for coding agents that also want the verbatim words). When false, only the
	/// rewritten text is pasted — e.g. a finished email or cleaned-up note.
	public var appendTranscript: Bool

	public init(id: UUID, name: String, prompt: String, appendTranscript: Bool) {
		self.id = id
		self.name = name
		self.prompt = prompt
		self.appendTranscript = appendTranscript
	}
}

public extension GeminiPromptStructuring {
	// Stable ids for the built-in profiles so selection and "reset to template" survive edits.
	static let codingProfileID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
	static let generalProfileID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
	static let emailProfileID = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!
	static let meetingProfileID = UUID(uuidString: "44444444-4444-4444-4444-444444444444")!

	/// The curated set shipped by default. The first (Coding) matches the original behavior.
	static let defaultProfiles: [GeminiPromptProfile] = [
		GeminiPromptProfile(id: codingProfileID, name: "Coding", prompt: defaultSystemPrompt, appendTranscript: true),
		GeminiPromptProfile(id: generalProfileID, name: "General cleanup", prompt: generalCleanupPrompt, appendTranscript: false),
		GeminiPromptProfile(id: emailProfileID, name: "Email & Message", prompt: emailPrompt, appendTranscript: false),
		GeminiPromptProfile(id: meetingProfileID, name: "Meeting Notes", prompt: meetingNotesPrompt, appendTranscript: false),
	]

	/// The template prompt for a built-in profile id, used by "Reset to template".
	static func templatePrompt(for id: UUID) -> String? {
		defaultProfiles.first(where: { $0.id == id })?.prompt
	}

	static let generalCleanupPrompt = """
	You clean up dictated speech into clear, well-punctuated text WITHOUT changing the meaning or adding content.

	RULES
	1. Fix punctuation, capitalization, and obvious transcription slips, but keep the speaker's own words and tone.
	2. Remove filler words, false starts, repetition, and abandoned thoughts. If the speaker corrects themselves, keep only the corrected version.
	3. Do not add facts, opinions, or details that were not said. Do not summarize away substance.
	4. Preserve names, numbers, quotes, and technical terms verbatim. If a term looks like a mishearing, leave it as-is.
	5. Break long runs into readable sentences and paragraphs.
	6. Output only the cleaned-up text. No preamble, no commentary, no headings.
	"""

	static let emailPrompt = """
	You turn dictated speech into a clear, polite written message (email or chat) that is ready to send.

	RULES
	1. Keep the speaker's intent, facts, names, and specifics exactly. Never invent recipients, details, or commitments.
	2. Remove filler, repetition, and false starts. Organize into short, natural paragraphs.
	3. Use a warm, professional tone. Do not add a greeting or sign-off unless the speaker dictated one.
	4. Preserve any quoted text, numbers, dates, and links verbatim.
	5. Do not add a subject line unless the speaker asked for one.
	6. Output only the message text. No preamble, no commentary.
	"""

	static let meetingNotesPrompt = """
	You turn dictated speech into concise, organized notes.

	RULES
	1. Capture only what was actually said. Never invent decisions, owners, dates, or action items.
	2. Remove filler, repetition, and false starts. Keep names, numbers, and technical terms verbatim.
	3. Group related points and use short bullets.
	4. If the speaker clearly stated tasks or follow-ups, list them under Action Items (with owner/date only if stated).
	5. Omit any section that has no content.
	6. Output only the notes. No preamble, no commentary.

	OUTPUT FORMAT

	## Summary
	One or two sentences.

	## Notes
	- ...

	## Action Items
	- ...
	"""
}
