import Foundation

/// One decision. Register observations before sending them. Providers report
/// which generation incorporated a revision, independently of socket identity.
/// An acknowledgment covers all ordered patches through that revision.
public struct GlideGenerationBinding:Sendable {
    public enum Failure:Error {case duplicate, unknown, outOfOrder, retired, unconfirmed}
    private var order:[UUID:Int]
    private var applied = -1
    private var generations = Set<UUID>()
    public private(set) var generation:UUID?
    public private(set) var latest:UUID
    public private(set) var continued = 0
    public private(set) var replaced = 0

    /// Provider identity and monotonic client timings for one accepted command.
    /// Timing starts at observation submission, not at remote model startup.
    public struct CommandTiming:Sendable {
        public enum Path:String,Sendable {case initial, beforeOutput, continued, replaced}
        public let path:Path
        public let evidence:UUID
        public let generation:UUID
        public let firstFragment:Duration?
        public let latestSubmission:Duration
        public let latestAcknowledgment:Duration
        public let command:Duration
    }
    private let started = ContinuousClock.now
    private var submitted:Duration = .zero
    private var acknowledged:Duration = .zero
    private var first:(evidence:UUID,generation:UUID,elapsed:Duration)?

    public init(initial:UUID) {
        latest = initial
        order = [initial:0]
    }

    public mutating func submit(_ evidence:UUID) throws {
        guard order[evidence] == nil else {throw Failure.duplicate}
        order[evidence] = order.count
        latest = evidence
        submitted = started.duration(to:.now)
    }

    public mutating func acknowledge(_ evidence:UUID,on id:UUID) throws {
        guard let index = order[evidence] else {throw Failure.unknown}
        guard index > applied else {throw Failure.outOfOrder}
        if generation == id {
            continued += 1
        } else {
            guard generations.insert(id).inserted else {throw Failure.retired}
            if generation != nil {replaced += 1}
            generation = id
        }
        applied = index
        acknowledged = started.duration(to:.now)
    }

    public mutating func fragment(_ evidence:UUID,on id:UUID) throws {
        try requireCurrent(evidence,on:id)
        if first == nil {first = (evidence,id,started.duration(to:.now))}
    }

    public func commandTiming(_ evidence:UUID,on id:UUID) throws -> CommandTiming {
        try requireCurrent(evidence,on:id)
        let path:CommandTiming.Path
        if order.count == 1 {path = .initial}
        else if let first, first.evidence != evidence {
            path = first.generation == id ? .continued : .replaced
        } else {path = .beforeOutput}
        return CommandTiming(path:path,evidence:evidence,generation:id,firstFragment:first?.elapsed,
                             latestSubmission:submitted,latestAcknowledgment:acknowledged,
                             command:started.duration(to:.now))
    }

    public func requireCurrent(_ evidence:UUID,on id:UUID) throws {
        guard latest == evidence, generation == id, applied == order[evidence] else {
            throw Failure.unconfirmed
        }
    }
}
