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

    public init(initial:UUID) {
        latest = initial
        order = [initial:0]
    }

    public mutating func submit(_ evidence:UUID) throws {
        guard order[evidence] == nil else {throw Failure.duplicate}
        order[evidence] = order.count
        latest = evidence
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
    }

    public func requireCurrent(_ evidence:UUID,on id:UUID) throws {
        guard latest == evidence, generation == id, applied == order[evidence] else {
            throw Failure.unconfirmed
        }
    }
}
