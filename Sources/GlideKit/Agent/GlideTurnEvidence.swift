import Foundation

/// Optional host checks that need a live view of the desktop, including when
/// the engine returns text without issuing another tool call.
public protocol GlideTurnVerifier: GlideToolExecutor {
    func beginTurn(goal: String, steering: Bool) async
    func resetSession() async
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
    func resetSession() async {}
    func requiredUserDecision() async -> String? { nil }
    func assessment() async -> GlideTurnAssessment {
        guard let reason = await completionConcern() else { return .complete }
        return .incomplete(reason: reason, pending: ["host"])
    }
}

/// Keep observed sources separate from the list of windows merely discovered.
/// IDs stay local to a turn and should identify the actual content surface.
public struct GlideTurnEvidence: Sendable {
    public struct FileStamp: Equatable, Sendable {
        public let size: UInt32
        public let crc32: UInt32
        public init(size: UInt32, crc32: UInt32) {
            self.size = size
            self.crc32 = crc32
        }
    }
    private var observed = Set<UInt32>()
    private var required = Set<UInt32>()
    private var originals = Set<URL>()
    private var originalStamps: [URL: FileStamp] = [:]
    public init() {}

    public mutating func require(_ ids: [UInt32]) { required.formUnion(ids) }
    public mutating func observe(_ id: UInt32) {
        if id != 0 { observed.insert(id) }
    }
    public var missing: [UInt32] { required.subtracting(observed).sorted() }
    public mutating func protect(_ document: URL) {
        let canonical = document.standardizedFileURL
        originals.insert(canonical)
        if originalStamps[canonical] == nil,
           let sum = GlideFileDelivery.fileChecksum(canonical) {
            originalStamps[canonical] = FileStamp(size: sum.size, crc32: sum.crc32)
        }
    }
    public func isProtected(_ document: URL) -> Bool {
        originals.contains(document.standardizedFileURL)
    }
    /// Independently re-verify every protected original that had a disk checksum
    /// when protected. Returns URLs of any original that disappeared or changed.
    public func modifiedProtectedOriginals() -> [URL] {
        var changed = [URL]()
        for (url, expected) in originalStamps {
            guard let live = GlideFileDelivery.fileChecksum(url),
                  live.size == expected.size && live.crc32 == expected.crc32 else {
                changed.append(url)
                continue
            }
        }
        return changed.sorted { $0.path < $1.path }
    }
    public mutating func restart(steering: Bool) {
        required.removeAll()
        observed.removeAll()
        if !steering {
            originals.removeAll()
            originalStamps.removeAll()
        }
    }
}

/// Conversation-scoped document identity ledger carried across follow-up turns.
/// Tracks files by canonical URL and OS file identity (device + inode) so
/// follow-ups always target the original document rather than an unintended
/// same-named sibling copy.
public struct GlideDocumentLedger: Sendable {
    public struct Entry: Equatable, Sendable {
        public enum Role: Sendable, Equatable {
            case inPlaceOriginal
            case createdCopy
            case deliveredOutput
        }
        public let url: URL
        public let identity: GlideFileDelivery.FileIdentity?
        public let role: Role
    }

    private var originalsByName: [String: Entry] = [:]
    private var entriesByURL: [URL: Entry] = [:]
    public init() {}

    public mutating func reset() {
        originalsByName.removeAll()
        entriesByURL.removeAll()
    }

    /// Record an existing file-backed document edited or saved in place.
    /// Never overwrites an already-recorded original for the same basename with
    /// a different path (such as an accidental Save As sibling).
    public mutating func recordOriginal(_ url: URL) {
        let canonical = url.standardizedFileURL
        let name = canonical.lastPathComponent
        guard !name.isEmpty else { return }
        let id = try? GlideFileDelivery(createdFile: canonical).fileIdentity
        if let existing = originalsByName[name], existing.url != canonical {
            if let id, let existingID = existing.identity, id == existingID {
                // Same inode moved or aliased; update URL.
                let updated = Entry(url: canonical, identity: id, role: .inPlaceOriginal)
                originalsByName[name] = updated
                entriesByURL[canonical] = updated
            }
            return
        }
        let entry = Entry(url: canonical, identity: id, role: .inPlaceOriginal)
        originalsByName[name] = entry
        entriesByURL[canonical] = entry
    }

    public mutating func recordCopy(_ url: URL) {
        let canonical = url.standardizedFileURL
        let id = try? GlideFileDelivery(createdFile: canonical).fileIdentity
        entriesByURL[canonical] = Entry(url: canonical, identity: id, role: .createdCopy)
    }

    public mutating func recordDelivered(from source: URL, to destination: URL, identity: GlideFileDelivery.FileIdentity) {
        let oldCanonical = source.standardizedFileURL
        let newCanonical = destination.standardizedFileURL
        if oldCanonical != newCanonical {
            entriesByURL.removeValue(forKey: oldCanonical)
        }
        entriesByURL[newCanonical] = Entry(url: newCanonical, identity: identity, role: .deliveredOutput)
    }

    /// Returns the original document's URL if `candidate` shares a basename with
    /// an earlier in-place original but points to a different file on disk.
    public func originalConflict(for candidate: URL) -> URL? {
        let canonical = candidate.standardizedFileURL
        guard let original = originalsByName[canonical.lastPathComponent],
              original.url != canonical else { return nil }
        if let originalID = original.identity,
           let candidateID = try? GlideFileDelivery(createdFile: canonical).fileIdentity,
           originalID == candidateID {
            return nil
        }
        return original.url
    }

    public func original(named basename: String) -> Entry? {
        originalsByName[basename]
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
