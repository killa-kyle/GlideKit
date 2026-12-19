import Foundation
import CryptoKit

/// Session-local history. Hosts own the lifetime and must isolate it by trust scope.
/// This type never writes a file or grants the agent access to prior tasks.
public struct GlideTaskHistory<Value: Codable & Equatable> {
    public struct Entry: Codable, Identifiable, Equatable {
        public let id:Int
        public let value:Value
    }
    public struct Checkpoint: Codable, Equatable {
        public let sessionID:UUID
        public let revision:Int
        public let lastUpdateID:UUID?
    }
    public struct Update: Codable, Equatable {
        public let updateID:UUID
        public let base:Checkpoint
        public let append:[Value]
        public let deletions:[Int]

        public init(base:Checkpoint,append:[Value],deletions:[Int] = [],updateID:UUID = UUID()) {
            self.updateID = updateID
            self.base = base
            self.append = append
            self.deletions = deletions
        }
    }
    public enum Failure: Error {case conflict, invalid, oversized, incomplete, interleaved}

    private struct Snapshot:Codable {
        var version = 1
        var checkpoint = Checkpoint(sessionID:UUID(),revision:0,lastUpdateID:nil)
        var nextTaskID = 1
        var tasks:[Entry] = []
        var receipt:Data?
    }

    private var state = Snapshot()
    public var checkpoint:Checkpoint {state.checkpoint}
    public var nextTaskID:Int {state.nextTaskID}
    public var entries:[Entry] {state.tasks}
    public static var capacity:Int {128}
    private static var byteLimit:Int {7 * 1024 * 1024}

    public init() {}
    public init(snapshot:Data, matching expected:Checkpoint) throws {
        guard snapshot.count <= Self.byteLimit else {throw Failure.oversized}
        let decoded = try JSONDecoder().decode(Snapshot.self,from:snapshot)
        guard decoded.version == 1, decoded.checkpoint == expected,
              expected.revision >= 0, decoded.nextTaskID > 0,
              decoded.tasks.count <= Self.capacity,
              (expected.revision == 0 ? (expected.lastUpdateID == nil && decoded.receipt == nil && decoded.nextTaskID == 1) :
                (expected.lastUpdateID != nil && decoded.receipt?.count == 32)) else {throw Failure.invalid}
        var previous = 0
        for task in decoded.tasks {
            guard task.id > previous, task.id < decoded.nextTaskID else {throw Failure.invalid}
            previous = task.id
        }
        state = decoded
    }

    private static func encode<T:Encodable>(_ value:T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(value)
        guard bytes.count <= byteLimit else {throw Failure.oversized}
        return bytes
    }
    public func snapshot() throws -> Data {try Self.encode(state)}

    /// Return only after committing the supplied update. Repeating the last
    /// identical update produces another acknowledgement at the same revision.
    /// This is session memory. Durable storage remains the host's responsibility.
    public mutating func commit(_ update:Update) throws -> GlideMemoryReceipt {
        try Task.checkCancellation()
        try apply(update)
        return GlideMemoryReceipt(updateID:update.updateID,revision:checkpoint.revision)
    }

    /// Corrections delete old entries and allocate new IDs in the same commit.
    /// Retain the receipt digest so retries don't keep deleted text alive.
    @discardableResult public mutating func apply(_ update:Update) throws -> Bool {
        guard update.append.count <= Self.capacity, update.deletions.count <= Self.capacity,
              !update.append.isEmpty || !update.deletions.isEmpty else {throw Failure.invalid}
        let digest = Data(SHA256.hash(data:try Self.encode(update)))
        if checkpoint.lastUpdateID == update.updateID {
            guard digest == state.receipt else {throw Failure.conflict}
            return false
        }
        guard update.base == checkpoint, checkpoint.revision < Int.max,
              update.append.count <= Int.max - state.nextTaskID else {throw Failure.conflict}
        let removed = Set(update.deletions)
        guard removed.count == update.deletions.count,
              removed.isSubset(of:Set(state.tasks.map(\.id))) else {throw Failure.invalid}
        var next = state
        next.tasks.removeAll {removed.contains($0.id)}
        for value in update.append {
            next.tasks.append(Entry(id:next.nextTaskID,value:value))
            next.nextTaskID += 1
        }
        next.tasks = Array(next.tasks.suffix(Self.capacity))
        next.receipt = digest
        next.checkpoint = Checkpoint(sessionID:checkpoint.sessionID,revision:checkpoint.revision+1,lastUpdateID:update.updateID)
        _ = try Self.encode(next)
        state = next
        return true
    }

    /// All pages use the same checkpoint. Restart pagination after a mutation.
    public func page(at expected:Checkpoint,before:Int? = nil,limit:Int = 16) throws -> [Entry] {
        guard expected == checkpoint else {throw Failure.conflict}
        guard (1...Self.capacity).contains(limit) else {throw Failure.invalid}
        let end = before ?? nextTaskID
        return Array(entries.lazy.reversed().filter {$0.id < end}.prefix(limit))
    }

    public struct Assembler {
        private var id:UUID?
        private var count = 0
        private var nextIndex = 0
        private var bytes = Data()
        public init() {}
        public mutating func receive(updateID:UUID,index:Int,count:Int,data:Data) throws -> Update? {
            do {
                if let id, id != updateID {throw Failure.interleaved}
                guard (1...65536).contains(count), index == nextIndex, index < count,
                      id == nil || self.count == count, !data.isEmpty else {throw Failure.invalid}
                guard data.count <= GlideTaskHistory.byteLimit - bytes.count else {throw Failure.oversized}
                id = updateID
                self.count = count
                nextIndex += 1
                bytes.append(data)
                guard nextIndex == count else {return nil}
                let update = try JSONDecoder().decode(Update.self,from:bytes)
                guard update.updateID == updateID else {throw Failure.conflict}
                self = Self()
                return update
            } catch {
                self = Self()
                throw error
            }
        }
        public mutating func finish() throws {
            guard id == nil else {self = Self();throw Failure.incomplete}
        }
    }
}

/// Content-free acknowledgement. Neither an action permit nor input evidence.
public struct GlideMemoryReceipt: Encodable, Sendable {
    public let type = "memory.updated"
    public let outcome = "committed"
    public let eventID = UUID()
    public let updateID:UUID
    public let revision:Int

    enum CodingKeys:String,CodingKey {
        case type, outcome, revision
        case eventID = "event_id", updateID = "update_id"
    }
}
