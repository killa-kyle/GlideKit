import Foundation

/// Provider side of one decision. A patch may describe only one of several
/// windows. Coalesce writes, never the contents of already admitted patches.
/// The caller binds output to the provider's actual evidence ID.
@MainActor public final class GlideProviderEvidence {
    public enum Failure:Error {case closed, duplicate, stale}
    public struct Batch:Sendable {
        public let revisions:[UUID]
        public let input:GlideVisionInput
        public var evidence:UUID {revisions[revisions.count-1]}
    }
    public typealias Upload = @MainActor (UUID,Batch) async throws -> Void
    private let upload:Upload
    private var queued = [(UUID,GlideVisionInput)]()
    private var seen:Set<UUID>
    private var sent:UUID
    private var closed = false
    public private(set) var latest:UUID

    public init(initial:UUID,upload:@escaping Upload) {
        latest = initial
        sent = initial
        seen = [initial]
        self.upload = upload
    }

    private lazy var stream = GlideEvidenceStream<UUID>(refresh:{ [weak self] permit in
        guard let self, !self.closed else {throw Failure.closed}
        guard !self.queued.isEmpty else {return .unchanged}
        let pending = self.queued
        self.queued.removeAll()
        let batch = Batch(revisions:pending.map(\.0),input:GlideVisionInput(joining:pending.map(\.1)))
        try await self.upload(permit,batch)
        try Task.checkCancellation()
        guard !self.closed else {throw Failure.closed}
        self.sent = batch.evidence
        return .sent
    })

    /// Issue once per provider response for single-steer transports.
    public func open(_ response:UUID) {stream.open(response)}

    /// Issue once for a writer able to consume updates continuously.
    /// Transport readiness alone says nothing about model acknowledgment.
    public func openContinuous(_ writer:UUID) {stream.openContinuous(writer)}

    public func append(_ input:GlideVisionInput,evidence:UUID) throws {
        try Task.checkCancellation()
        guard !closed else {throw Failure.closed}
        guard seen.insert(evidence).inserted else {cancel();throw Failure.duplicate}
        latest = evidence
        queued.append((evidence,input))
        guard stream.changed() else {cancel();throw Failure.closed}
    }

    /// Check the result's own stamp, never retag a completed response with
    /// the most recent request ID. Recheck after every await in the caller.
    public func requireCurrent(_ evidence:UUID) throws {
        try Task.checkCancellation()
        guard !closed else {throw Failure.closed}
        guard evidence == latest, sent == latest, queued.isEmpty, !stream.pending
        else {throw Failure.stale}
    }

    public func finish(matching evidence:UUID) async throws {
        defer {cancel()}
        try await stream.finish()
        try requireCurrent(evidence)
    }

    public func cancel() {
        closed = true
        queued.removeAll()
        stream.cancel()
    }
}
