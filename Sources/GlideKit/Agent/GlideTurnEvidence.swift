import Foundation

/// Optional host checks that need a live view of the desktop, including when
/// the engine returns text without issuing another tool call.
public protocol GlideTurnVerifier: GlideToolExecutor {
    func beginTurn(goal: String, steering: Bool) async
    func completionConcern() async -> String?
}

/// Keep observed sources separate from the list of windows merely discovered.
/// IDs stay local to a turn and should identify the actual content surface.
public struct GlideTurnEvidence: Sendable {
    private var observed = Set<UInt32>()
    private var required = Set<UInt32>()
    private var originals = Set<URL>()
    public init() {}

    public mutating func require(_ ids: [UInt32]) { required.formUnion(ids) }
    public mutating func observe(_ id: UInt32) {
        if id != 0 { observed.insert(id) }
    }
    public var missing: [UInt32] { required.subtracting(observed).sorted() }
    public mutating func protect(_ document: URL) {
        originals.insert(document.standardizedFileURL)
    }
    public func isProtected(_ document: URL) -> Bool {
        originals.contains(document.standardizedFileURL)
    }
    public mutating func restart(steering: Bool) {
        required.removeAll()
        observed.removeAll()
        if !steering { originals.removeAll() }
    }
}

/// Mechanical observations only. Neither a successful save nor a text match
/// establishes that the content satisfies the user's instructions.
public struct GlideTextReadback: Sendable {
    public let lineCount: Int
    public let characterCount: Int
    public let matchesInsertion: Bool
    public let matchesStorage: Bool?

    public init(editor: String, inserted: String, saved: String? = nil) {
        func normalized(_ value: String) -> String {
            value.replacingOccurrences(of: "\r\n", with: "\n")
        }
        let text = normalized(editor)
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        lineCount = lines.count - (lines.last?.isEmpty == true ? 1 : 0)
        characterCount = text.count
        matchesInsertion = text == normalized(inserted)
        matchesStorage = saved.map { normalized($0) == text }
    }
}

/// Advisory evidence only. A goal can name exclusions and destinations as
/// well as sources. A mention never authorizes a read or requires an edit.
public struct GlideSourceCoverage: Sendable {
    private var goal: String
    private var listed = Set<String>()
    private var observed = Set<String>()

    public init(goal: String) { self.goal = goal }

    public mutating func recordListing(folder: URL, labels: [String]) {
        guard folder.isFileURL else { return }
        for label in labels {
            let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (2...128).contains(name.count), name != "..", !name.contains("/"),
                  name.rangeOfCharacter(from: .controlCharacters) == nil,
                  goal.contains(name) else { continue }
            let pattern = #"(?<![\w.-])"# + NSRegularExpression.escapedPattern(for: name) + #"(?![\w-]|\.[\w])"#
            guard goal.range(of: pattern, options: .regularExpression) != nil else { continue }
            listed.insert(folder.appendingPathComponent(name, isDirectory: false).standardizedFileURL.path)
        }
    }

    public mutating func recordObservation(document: URL) {
        guard document.isFileURL else { return }
        observed.insert(document.standardizedFileURL.path)
    }

    public var listedOnly: [String] {
        listed.subtracting(observed).map { URL(fileURLWithPath: $0).lastPathComponent }.sorted()
    }
}
