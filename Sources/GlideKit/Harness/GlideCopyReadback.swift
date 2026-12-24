import Foundation

/// Turn-local facts for verified copies. This type conveys no read or write
/// permissions. Moving the same file preserves evidence, reusing a path does not.
public struct GlideCopyReadback<Value: Sendable>: Sendable {
    public typealias ID = GlideFileDelivery.FileIdentity
    private struct Record: Sendable {
        let owner: pid_t
        let value: Value
    }
    private var records: [ID: Record] = [:]
    public init() {}
    public var count: Int { records.count }

    public mutating func record(_ value: Value, id: ID, owner: pid_t) {
        guard records.count < 16, records[id] == nil else { return }
        records[id] = Record(owner: owner, value: value)
    }

    public func value(for id: ID, owner: pid_t) -> Value? {
        guard let record = records[id], record.owner == owner else { return nil }
        return record.value
    }

    /// Called only for an in-place save verified by the host on the same document.
    public mutating func verifiedSave(from before: ID, to after: ID, owner: pid_t) {
        guard before != after, records[after] == nil,
              let record = records[before], record.owner == owner else { return }
        records.removeValue(forKey: before)
        records[after] = record
    }
}
