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

/// The minimal contiguous span outside the common prefix and suffix.
/// This measures net change, without assigning intent to the edit.
public struct GlideEditSpan: Equatable, Sendable {
    public let offset: Int
    public let originalLength: Int
    public let removed: Int
    public let inserted: Int

    public init(original: String, current: String) {
        let old = original.utf16, new = current.utf16
        originalLength = old.count
        let shared = min(old.count, new.count)
        var prefix = 0
        for (a, b) in zip(old, new) {
            guard a == b else { break }
            prefix += 1
        }
        var suffix = 0
        if prefix < shared {
            for (a, b) in zip(old.reversed(), new.reversed()) {
                guard suffix < shared - prefix, a == b else { break }
                suffix += 1
            }
        }
        offset = prefix
        removed = old.count - prefix - suffix
        inserted = new.count - prefix - suffix
    }
}

/// Recent successful dispatches, not an assertion about their effects.
/// A fingerprint is local to this process and never included in feedback.
public struct GlideDispatchHistory<Scope: Hashable> {
    private var events: [(scope: Scope, fingerprint: Int, label: String)] = []
    public init() {}

    public mutating func record(_ label: String, fingerprint: Int, in scope: Scope) {
        if events.count == 64 { events.removeFirst() }
        events.append((scope, fingerprint, String(label.prefix(100))))
    }

    public func summary(in scope: Scope) -> String {
        let recent = events.filter { $0.scope == scope }.suffix(12)
        var runs: [(id: Int, name: String, count: Int)] = []
        for event in recent {
            if runs.last?.id == event.fingerprint {
                runs[runs.count - 1].count += 1
            } else {
                runs.append((event.fingerprint, event.label, 1))
            }
        }
        return runs.map { $0.count == 1 ? $0.name : "\($0.name) ×\($0.count)" }.joined(separator: " → ")
    }
}
