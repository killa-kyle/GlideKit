import Foundation

/// Optional host checks that need a live view of the desktop, including when
/// the engine returns text without issuing another tool call.
public protocol GlideTurnVerifier: GlideToolExecutor {
    func beginTurn(goal: String, steering: Bool) async
    func completionConcern() async -> String?
    func assessment() async -> GlideTurnAssessment
    func requiredUserDecision() async -> String?
}

/// Stable IDs describe outstanding outcomes, independent of the tool used.
/// Only use needsUser for a decision, access issue or explicit refusal.
public enum GlideTurnAssessment: Sendable, Equatable {
    case complete
    case needsUser(String)
    case incomplete(reason: String, pending: Set<String>)
}

public extension GlideTurnVerifier {
    func requiredUserDecision() async -> String? { nil }
    func assessment() async -> GlideTurnAssessment {
        guard let reason = await completionConcern() else { return .complete }
        return .incomplete(reason: reason, pending: ["host"])
    }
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
    private var opened = Set<String>()

    /// Called only after a host-authorized Open. A folder listing or a title
    /// match alone cannot satisfy a document handoff.
    public mutating func beginHandoff(folder: URL, document: URL) -> Bool {
        guard folder.isFileURL, document.isFileURL, !document.hasDirectoryPath,
              document.standardizedFileURL.deletingLastPathComponent().path == folder.standardizedFileURL.path
        else { return false }
        recordListing(folder: folder, labels: [document.lastPathComponent])
        let identity = document.standardizedFileURL.path
        guard listed.contains(identity) else { return false }
        opened.insert(identity)
        return true
    }

    public var unobservedHandoffs: [String] {
        opened.subtracting(observed).map { URL(fileURLWithPath: $0).lastPathComponent }.sorted()
    }
    private var observed = Set<String>()
    private var previousTitle: [UInt32: String] = [:]
    private var conflicts = Set<String>()

    /// Only challenge a contradictory read of an unchanged window. A title
    /// change, browser suffix or normal same-window document switch is valid.
    public mutating func reconcile(window: UInt32, requested: String?, live: String) -> Bool {
        let name = requested?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard window != 0, !live.isEmpty, !name.isEmpty else { return true }
        if live.localizedCaseInsensitiveContains(name) {
            previousTitle[window] = name
            return true
        }
        guard let previous = previousTitle[window], previous != name,
              live.localizedCaseInsensitiveContains(previous),
              goal.contains(previous), goal.contains(name) else { return true }
        conflicts.insert(name)
        return false
    }

    public mutating func observedTitle(_ title: String) {
        conflicts = conflicts.filter { !title.localizedCaseInsensitiveContains($0) }
    }

    /// Preserve a missed explicit source even when resolution failed before
    /// there was a window to compare. Ignore speculative app/window probes.
    @discardableResult
    public mutating func failedLookup(_ title: String?) -> Bool {
        guard let name = title?.trimmingCharacters(in: .whitespacesAndNewlines),
              namedInGoal(name) else { return false }
        conflicts.insert(name)
        return true
    }

    private func namedInGoal(_ name: String) -> Bool {
        guard (2...128).contains(name.count), name != "..", !name.contains("/"),
              name.rangeOfCharacter(from: .controlCharacters) == nil,
              goal.contains(name) else { return false }
        let pattern = #"(?<![\w.-])"# + NSRegularExpression.escapedPattern(for: name) + #"(?![\w-]|\.[\w])"#
        return goal.range(of: pattern, options: .regularExpression) != nil
    }

    public var unresolvedTitles: [String] { conflicts.sorted() }

    public init(goal: String) { self.goal = goal }

    public mutating func recordListing(folder: URL, labels: [String]) {
        guard folder.isFileURL else { return }
        for label in labels {
            let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard namedInGoal(name) else { continue }
            listed.insert(folder.appendingPathComponent(name, isDirectory: false).standardizedFileURL.path)
        }
    }

    public mutating func recordObservation(document: URL) {
        guard document.isFileURL else { return }
        conflicts.remove(document.lastPathComponent)
        observed.insert(document.standardizedFileURL.path)
    }

    public var listedOnly: [String] {
        listed.subtracting(observed).map { URL(fileURLWithPath: $0).lastPathComponent }.sorted()
    }
}

public extension GlideTurnEvidence {
    /// Match every item in a proposed file handoff. Never accept a subset,
    /// a duplicate basename or an original protected by a copy request.
    func matchesDelivery(items: [URL], folder: URL, destinations: Set<URL>) -> Bool {
        guard folder.isFileURL, !items.isEmpty, !destinations.isEmpty else { return false }
        var proposed = Set<URL>()
        for item in items {
            guard item.isFileURL, !isProtected(item),
                  item.deletingLastPathComponent().standardizedFileURL.path != folder.standardizedFileURL.path
            else { return false }
            let target = folder.appendingPathComponent(item.lastPathComponent, isDirectory: false).standardizedFileURL
            guard proposed.insert(target).inserted else { return false }
        }
        return proposed == Set(destinations.map { $0.standardizedFileURL })
    }
}
