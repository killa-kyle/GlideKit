import Foundation

/// One token per capture generation. Never use freshness alone to authorize input.
public struct GlideCaptureGeneration: Sendable {
    public private(set) var token = UUID()
    public init() {}
    public mutating func retire() { token = UUID() }
    public func accepts(_ snapshot: UUID) -> Bool { snapshot == token }
}

/// Compare a native edit in the same field. AX offsets count UTF-16 units.
public struct GlideTextMutation: Sendable {
    public enum Outcome: String, Sendable { case applied, unchanged, different, uncertain }
    private let before: String
    private let expected: String
    public let selection: NSRange
    public let alreadyPresent: Bool

    public init?(before: String, selection: NSRange, input: String) {
        guard !input.isEmpty, selection.location >= 0, selection.length >= 0,
              selection.location <= before.utf16.count,
              selection.length <= before.utf16.count - selection.location,
              let range = Range(selection, in: before),
              range.lowerBound.samePosition(in: before) != nil,
              range.upperBound.samePosition(in: before) != nil else { return nil }
        self.before = before
        expected = before.replacingCharacters(in: range, with: input)
        self.selection = selection
        alreadyPresent = before.contains(input)
    }

    public func outcome(after: String?) -> Outcome {
        guard let after else { return .uncertain }
        if before == after { return before == expected ? .uncertain : .unchanged }
        return expected == after ? .applied : .different
    }
}
