import Foundation

/// One in-memory workflow across provider calls and host task replacements.
/// The host maps opaque IDs to live resources. No authorization, screen data,
/// transport, or executable command is inherited by starting another turn.
public struct GlideWorkflow: Sendable {
    public struct Revision: Equatable, Sendable {
        public let id: UUID
        public let request: String
        public let correction: Bool
    }
    public struct Effect: Equatable, Sendable {
        public let revision: UUID
        public let receipt: UUID
        public let target: UUID
        public let fingerprint: Data
        public let verified: Bool
    }
    public enum Admission: Equatable, Sendable {
        case stale, inspect, alreadyApplied, proceed
    }
    public private(set) var revisions: [Revision] = []
    public private(set) var effects: [Effect] = []
    public private(set) var workingCopy: UUID?
    /// Host-resolved access to artifacts in a workflow. A target is an
    /// opaque identity, never a window title or provider-supplied index.
    public enum Access: Sendable, Equatable { case readOnly, writable }
    public enum Operation: Sendable { case inspect, navigate, mutate }
    public private(set) var access: [UUID:Access] = [:]

    /// Narrowing takes effect immediately. An older plan cannot expand a
    /// restriction. Replace the workflow to change an existing protected role.
    @discardableResult
    public mutating func bindAccess(_ mode:Access, target:UUID, for revision:Revision) -> Bool {
        guard revisions.last == revision else {return false}
        if mode == .writable {
            guard access[target] != .readOnly, workingCopy == nil || workingCopy == target else {return false}
        }
        access[target] = mode
        return true
    }

    /// The caller must re-resolve the live target and grant on every dispatch.
    /// Access alone never confers permission to capture or post input.
    public func permits(_ operation:Operation, for revision:Revision, target:UUID,
                        liveTarget:UUID?, focused:Bool, authorized:Bool) -> Bool {
        guard authorized, revision == revisions.last, liveTarget == target,
              let mode = access[target] else {return false}
        switch operation {
        case .inspect: return true
        case .navigate: return focused
        case .mutate: return focused && mode == .writable && (workingCopy == nil || workingCopy == target)
        }
    }

    public init() {}

    @discardableResult
    public mutating func begin(_ request: String, correction: Bool = false) -> Revision {
        let next = Revision(id: UUID(), request: request, correction: correction)
        revisions.append(next)
        return next
    }

    public mutating func bindCopy(_ target: UUID, for revision: Revision) -> Bool {
        guard revision == revisions.last, workingCopy == nil || workingCopy == target else {return false}
        workingCopy = target
        return true
    }

    /// A late delivery from a retired plan is still a possible side effect.
    /// Accept the evidence, never an instruction from that revision.
    public mutating func record(_ revision: Revision, receipt: UUID, target: UUID,
                                fingerprint: Data, verified: Bool) {
        guard revisions.contains(revision), !fingerprint.isEmpty,
              !effects.contains(where: { $0.receipt == receipt && $0.fingerprint == fingerprint }) else {return}
        effects.append(Effect(revision: revision.id, receipt: receipt, target: target,
                              fingerprint: fingerprint, verified: verified))
    }

    /// Use fresh readback, including for a previously verified effect that
    /// the user might since have undone. Unknown is never evidence of absence.
    public func admission(_ revision: Revision, target: UUID, fingerprint: Data,
                          present: Bool?) -> Admission {
        guard revision == revisions.last else {return .stale}
        guard effects.contains(where: { $0.target == target && $0.fingerprint == fingerprint }) else {return .proceed}
        guard let present else {return .inspect}
        return present ? .alreadyApplied : .proceed
    }
}
