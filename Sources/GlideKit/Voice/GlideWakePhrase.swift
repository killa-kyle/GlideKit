import Foundation

/// During speech playback only a wake phrase may interrupt. Never execute the partial.
public struct GlideWakePhrase: Sendable {
    private let words: [String]

    public init(_ phrase: String = "Hey Glide") {
        words = Self.tokens(phrase)
    }

    public func matches(_ transcript: String) -> Bool {
        let tokens = Self.tokens(transcript)
        guard !words.isEmpty, tokens.count >= words.count else { return false }
        return (0...(tokens.count - words.count)).contains {
            tokens[$0...].starts(with: words)
        }
    }

    private static func tokens(_ input: String) -> [String] {
        input.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }
}
