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

/// In-memory Responses content for one already approved window. Never logs or uploads.
public struct GlideVisionInput: Sendable {
    public enum Failure: Error { case invalidFrame }
    public let content: [[String: String]]

    public struct Source:Sendable {
        public let label:String
        public let jpeg:Data

        public init(label:String,jpeg:Data) {
            self.label = label
            self.jpeg = jpeg
        }
    }

    /// Serialize in command order, keeping each source label adjacent to its
    /// image even when the underlying inspections finished out of order.
    public init(prompt:String,sources:[Source]) throws {
        var parts = [["type":"input_text","text":prompt]]
        var labels = Set<String>()
        guard !sources.isEmpty else {throw Failure.invalidFrame}
        for source in sources {
            let label = source.label.trimmingCharacters(in:.whitespacesAndNewlines)
            guard !label.isEmpty, labels.insert(label).inserted else {throw Failure.invalidFrame}
            parts += try Self(prompt:label,jpeg:source.jpeg).content
        }
        content = parts
    }

    public init(prompt: String, jpeg: Data? = nil) throws {
        var parts = [["type":"input_text", "text":prompt]]
        if let jpeg {
            guard jpeg.count <= 2_097_152, jpeg.starts(with:[0xff,0xd8,0xff]),
                  jpeg.suffix(2).elementsEqual([0xff,0xd9]) else { throw Failure.invalidFrame }
            parts.append(["type":"input_image", "detail":"auto",
                          "image_url":"data:image/jpeg;base64," + jpeg.base64EncodedString()])
        }
        content = parts
    }
}
