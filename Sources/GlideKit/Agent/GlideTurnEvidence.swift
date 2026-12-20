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
