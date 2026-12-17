import Foundation

/// Provider-neutral events for one engine turn. Deltas are progress only.
/// The adapter must verify provider completion and exclude refusals before ready.
public struct GlideDecisionChannel {
    public struct Update: Codable, Equatable {
        public enum Operation: String, Codable { case begin, delta, ready, cancelled }
        public let id: UUID
        public let op: Operation
        public let append: String?
        public let command: GlideDecision?

        public init(id: UUID, op: Operation, append: String? = nil, command: GlideDecision? = nil) {
            self.id = id
            self.op = op
            self.append = append
            self.command = command
        }
    }

    public struct Batch: Codable, Equatable {
        public let batch: UInt64
        public let updates: [Update]
        public init(batch: UInt64, updates: [Update]) {
            self.batch = batch
            self.updates = updates
        }
    }

    public enum Phase { case idle, receiving, ready, cancelled }
    public enum Failure: Error { case invalidBatch, invalidUpdate, tooLarge }
    public let id: UUID
    public private(set) var phase: Phase = .idle
    public private(set) var deltaBytes = 0
    private var sequence: GlideBatchSequence
    public var nextBatch: UInt64 { sequence.expected }

    public init(id: UUID, first: UInt64 = 0) {
        self.id = id
        sequence = GlideBatchSequence(first:first)
    }

    /// Atomic. Reject a whole batch if any update is stale or follows a terminal update.
    /// A returned proposal still requires GlideEngineSession.admit and local authorization.
    public mutating func receive(_ batch: Batch) throws -> GlideDecision? {
        var next = self
        guard (1...256).contains(batch.updates.count), next.sequence.admit(batch.batch) else {
            throw Failure.invalidBatch
        }
        var proposal: GlideDecision?
        for update in batch.updates {
            guard update.id == id else {throw Failure.invalidUpdate}
            switch (next.phase,update.op) {
            case (.idle,.begin) where update.append == nil && update.command == nil:
                next.phase = .receiving
            case (.receiving,.delta) where update.command == nil:
                guard let fragment = update.append else {throw Failure.invalidUpdate}
                guard fragment.utf8.count <= 2_097_152 - next.deltaBytes else {throw Failure.tooLarge}
                next.deltaBytes += fragment.utf8.count
            case (.receiving,.ready) where update.append == nil:
                guard let command = update.command else {throw Failure.invalidUpdate}
                next.phase = .ready
                proposal = command
            case (.receiving,.cancelled) where update.append == nil && update.command == nil:
                next.phase = .cancelled
            default: throw Failure.invalidUpdate
            }
        }
        self = next
        return proposal
    }

    @discardableResult public mutating func receive(_ op: Update.Operation, append: String? = nil,
                                                   command: GlideDecision? = nil) throws -> GlideDecision? {
        try receive(Batch(batch:nextBatch,updates:[Update(id:id,op:op,append:append,command:command)]))
    }
}
