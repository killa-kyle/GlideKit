#if SWIFT_PACKAGE
import GlideHarness
#endif
import Foundation

/// Optional host checks that need a live view of the desktop, including when
/// the engine returns text without issuing another tool call.
public protocol GlideTurnVerifier: GlideToolExecutor {
    func beginTurn(goal: String, steering: Bool) async
    func resetSession() async
    func completionConcern() async -> String?
    func assessment() async -> GlideTurnAssessment
    func assessment(reply: String) async -> GlideTurnAssessment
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
    func assessment(reply: String) async -> GlideTurnAssessment { await assessment() }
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
    private var initialStamps: [URL: FileStamp] = [:]
    private var originalStamps: [URL: FileStamp] = [:]
    public init() {}

    public mutating func require(_ ids: [UInt32]) { required.formUnion(ids) }
    public mutating func observe(_ id: UInt32) {
        if id != 0 { observed.insert(id) }
    }
    public var missing: [UInt32] { required.subtracting(observed).sorted() }

    /// Retain a file's initial on-disk checksum on first observation before any
    /// mutation occurs so a later `protect(_:)` compares against the true
    /// pre-mutation state rather than baking in an earlier accidental edit.
    public mutating func stampIfUnseen(_ document: URL) {
        let canonical = document.standardizedFileURL
        guard initialStamps[canonical] == nil,
              let sum = GlideFileDelivery.fileChecksum(canonical) else { return }
        initialStamps[canonical] = FileStamp(size: sum.size, crc32: sum.crc32)
    }

    public mutating func protect(_ document: URL) {
        let canonical = document.standardizedFileURL
        originals.insert(canonical)
        if originalStamps[canonical] == nil {
            if let initial = initialStamps[canonical] {
                originalStamps[canonical] = initial
            } else if let sum = GlideFileDelivery.fileChecksum(canonical) {
                let stamp = FileStamp(size: sum.size, crc32: sum.crc32)
                initialStamps[canonical] = stamp
                originalStamps[canonical] = stamp
            }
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

    /// Returns true when `copy` on disk has the exact same byte size and CRC32
    /// checksum as the protected `original` it was branched from.
    public func isUnchangedCopy(_ copy: URL, of original: URL) -> Bool {
        let canonical = original.standardizedFileURL
        guard let origStamp = originalStamps[canonical] ?? initialStamps[canonical] ?? GlideFileDelivery.fileChecksum(canonical).map({ FileStamp(size: $0.size, crc32: $0.crc32) }),
              let copySum = GlideFileDelivery.fileChecksum(copy.standardizedFileURL) else {
            return false
        }
        return copySum.size == origStamp.size && copySum.crc32 == origStamp.crc32
    }
    public mutating func restart(steering: Bool) {
        required.removeAll()
        observed.removeAll()
        if !steering {
            originals.removeAll()
            initialStamps.removeAll()
            originalStamps.removeAll()
        }
    }
}

/// Pure, host-independent completion gate evaluation so every positive and
/// negative outcome rule can be tested directly in GlideKitTests.
public struct GlideOutcomeAssessment: Sendable {
    public struct Input: Sendable {
        public let goal: String
        public let destinations: Set<URL>
        public let unsavedEdits: Set<URL>
        public let tamperedOriginals: [URL]
        public let unchangedCopies: [(copy: URL, original: URL)]
        public let extraSiblings: [(copy: URL, original: URL)]
        public let extraArchives: [URL]
        public init(
            goal: String,
            destinations: Set<URL> = [],
            unsavedEdits: Set<URL> = [],
            tamperedOriginals: [URL] = [],
            unchangedCopies: [(copy: URL, original: URL)] = [],
            extraSiblings: [(copy: URL, original: URL)] = [],
            extraArchives: [URL] = []
        ) {
            self.goal = goal
            self.destinations = destinations
            self.unsavedEdits = unsavedEdits
            self.tamperedOriginals = tamperedOriginals
            self.unchangedCopies = unchangedCopies
            self.extraSiblings = extraSiblings
            self.extraArchives = extraArchives
        }
    }

    /// True when the user's goal explicitly requests saving (and does not negate
    /// saving, e.g. "don't save" / "draft only"). Supports drafts and unsaved tasks.
    public static func goalRequestsSave(_ goal: String) -> Bool {
        guard let saveRegex = try? NSRegularExpression(pattern: #"(?i)\bsave\b"#) else { return false }
        let negation = try? NSRegularExpression(pattern: #"(?i)\b(?:don['’]?t|do\s+not|never|without|not|unsaved|leave\s+unsaved)\b[^.!?\n]{0,24}$"#)
        let range = NSRange(goal.startIndex..., in: goal)
        for match in saveRegex.matches(in: goal, range: range) {
            guard let r = Range(match.range, in: goal) else { continue }
            let start = goal.index(r.lowerBound, offsetBy: -32, limitedBy: goal.startIndex) ?? goal.startIndex
            let before = String(goal[start..<r.lowerBound])
            if let negation, negation.firstMatch(in: before, range: NSRange(before.startIndex..., in: before)) != nil {
                continue
            }
            return true
        }
        return false
    }

    public static func missingOutputFeedback(_ url: URL) -> String {
        "No verified file at the requested destination \(url.path). Earlier actions may have taken effect elsewhere. Check open documents and saved copies before retrying."
    }

    public static func evaluate(_ input: Input) -> GlideTurnAssessment {
        let missing = input.destinations.filter { url in
            guard url.resolvingSymlinksInPath().path == url.path,
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            else { return true }
            return values.isRegularFile != true || values.isSymbolicLink == true
        }
        var pending = Set(missing.map { "output:" + $0.path })
        if let url = missing.sorted(by: { $0.path < $1.path }).first {
            return .incomplete(
                reason: missingOutputFeedback(url),
                pending: pending
            )
        }
        if goalRequestsSave(input.goal), let unsaved = input.unsavedEdits.sorted(by: { $0.path < $1.path }).first {
            pending.insert("unsaved-edit:" + unsaved.path)
            return .incomplete(
                reason: "Text was edited in \(unsaved.lastPathComponent) but not saved to disk. Save the document and verify its saved contents before finishing.",
                pending: pending
            )
        }
        if let tampered = input.tamperedOriginals.first {
            return .incomplete(
                reason: "Protected original \(tampered.lastPathComponent) changed on disk. Verify the original file and stop if it was modified.",
                pending: ["protected:" + tampered.path]
            )
        }
        if let sibling = input.extraSiblings.first {
            return .incomplete(
                reason: "An unintended duplicate of \(sibling.copy.lastPathComponent) was created at \(sibling.copy.path). Edit and save the original document (\(sibling.original.path)) in place instead.",
                pending: ["sibling:" + sibling.copy.path]
            )
        }
        if let extraArchive = input.extraArchives.first {
            return .incomplete(
                reason: "A newly created archive (\(extraArchive.lastPathComponent)) still remains in \(extraArchive.deletingLastPathComponent().lastPathComponent). Call deliver_file or inspect both folders before finishing.",
                pending: ["extra-archive:" + extraArchive.path]
            )
        }
        if let unchanged = input.unchangedCopies.first {
            return .incomplete(
                reason: "No change verified on \(unchanged.copy.lastPathComponent): the file on disk is still byte-for-byte identical to the original \(unchanged.original.lastPathComponent). Apply the requested edit via the menu bar, confirm the updated screenshot, and save before finishing.",
                pending: ["unchanged:" + unchanged.copy.path]
            )
        }
        return .complete
    }
}

/// Conversation-scoped document identity ledger carried across follow-up turns.
/// Tracks originals ONLY from verified in-place saves or explicit user-named
/// paths (never from merely observing a same-named decoy window).
public struct GlideDocumentLedger: Sendable {
    public struct Entry: Equatable, Sendable {
        public let url: URL
        public let identity: GlideFileDelivery.FileIdentity?
    }

    private var originalsByName: [String: Entry] = [:]
    public init() {}

    public mutating func reset() {
        originalsByName.removeAll()
    }

    /// Bind an original document ONLY after a verified in-place save or an
    /// explicit path in the user's goal. Never overwrite an established original
    /// with a same-named sibling at a different path.
    public mutating func bindOriginal(_ url: URL) {
        let canonical = url.standardizedFileURL
        let name = canonical.lastPathComponent
        guard !name.isEmpty else { return }
        let id = try? GlideFileDelivery(createdFile: canonical).fileIdentity
        if let existing = originalsByName[name], existing.url != canonical {
            if let id, let existingID = existing.identity, id == existingID {
                originalsByName[name] = Entry(url: canonical, identity: id)
            }
            return
        }
        originalsByName[name] = Entry(url: canonical, identity: id)
    }

    /// Returns the original document's URL if `candidate` shares a basename with
    /// an earlier bound in-place original but points to a different file on disk.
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

    /// Describe the relationship to the last confirmed original, without
    /// assuming that a retained window or a matching name still identifies it.
    public func identityEvidence(for active: URL, scope: GlidePathGrant) -> String? {
        guard let entry = original(named: active.lastPathComponent), let prior = entry.identity,
              let live = try? GlideFileDelivery(createdFile: active).fileIdentity else { return nil }
        if active.standardizedFileURL != entry.url && live != prior {
            return "Same name, different file from the confirmed original. Check which document the request targets."
        }
        guard live == prior else {
            return "Document identity changed since the last verified save. Re-read before editing."
        }
        let outputs = scope.allowedDestinations.filter { scope.namesOutput($0) }
        guard !outputs.isEmpty, !outputs.contains(active) else { return nil }
        let names = outputs.map(\.lastPathComponent).sorted()
        return "Confirmed original remains in place. Separate delivery targets (untrusted names): " +
            String(reflecting: Array(names.prefix(8))) +
            ". A destination for another file does not authorize moving or duplicating this document."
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
