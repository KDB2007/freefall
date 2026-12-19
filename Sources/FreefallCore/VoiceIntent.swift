import Foundation

/// How a spoken instruction should be treated when the agent is already busy.
/// Only voice utterances are classified; typed instructions keep going through `submit`.
public enum VoiceIntent: Equatable, Sendable {
    /// Hard-stop the running task ("stop", "never mind", "forget it").
    case abort
    /// Keep steering the running task ("no, instead …", "actually …", "wait, …").
    case steer
    /// Anything else: normal instruction / steer behavior, unchanged.
    case instruction

    private static let abortFirstWords: Set<String> = [
        "stop", "cancel", "abort", "quit", "nevermind",
    ]

    private static let abortFirstTwoWords: Set<String> = [
        "never mind", "forget it", "stop it",
    ]

    /// Words that may follow a stop phrase without turning it into a request: "stop now",
    /// "stop it please", "never mind, cancel it". A content word after the phrase means the
    /// user is asking for something ("stop the music", "cancel all my meetings"), so it is
    /// not an abort.
    private static let abortFillerWords: Set<String> = [
        "now", "please", "it", "that", "this", "thanks", "thank", "you", "ok", "okay",
        "stop", "cancel", "abort", "quit",
    ]

    /// Classifies the opening words of a spoken utterance. Conservative on purpose: an abort
    /// starts with a stop phrase and has nothing but filler after it; anything else is unchanged.
    public static func classify(_ text: String) -> VoiceIntent {
        let words = normalizedWords(text)
        guard let first = words.first else { return .instruction }

        if isAbortPhrase(words) { return .abort }

        if first == "actually" || first == "wait" { return .steer }
        if first == "no", words.count >= 2, words[1] == "instead" { return .steer }
        return .instruction
    }

    private static func isAbortPhrase(_ words: [String]) -> Bool {
        guard let first = words.first else { return false }
        let consumed: Int
        if abortFirstWords.contains(first) {
            consumed = 1
        } else if words.count >= 2, abortFirstTwoWords.contains("\(first) \(words[1])") {
            consumed = 2
        } else {
            return false
        }
        return words.dropFirst(consumed).allSatisfy { abortFillerWords.contains($0) }
    }

    private static let punctuation = CharacterSet.punctuationCharacters.union(.symbols)

    private static func normalizedWords(_ text: String) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return trimmed.lowercased().split(whereSeparator: \.isWhitespace).compactMap { raw in
            let word = String(raw).trimmingCharacters(in: punctuation)
            return word.isEmpty ? nil : word
        }
    }
}
