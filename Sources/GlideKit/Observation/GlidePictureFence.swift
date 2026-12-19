import CoreMedia
import Foundation
import os

/// One host-clock domain per capture source. Reserve before encoding,
/// then validate again at publication. Never compare clocks across devices.
public final class GlidePictureFence:Sendable {
    public struct Permit:Sendable {
        fileprivate let owner:UUID
        fileprivate let generation:UInt64
        public let presented:CMTime
    }
    private struct State {
        var generation:UInt64 = 0
        var cutoff:CMTime?
        var latest:CMTime?
        var stopped = false
        var recentHigh:Int64?
        var retired:Int64?
        var lookups = Set<UUID>()

        func allows(_ time:CMTime) -> Bool {
            !stopped && lookups.isEmpty && time.isNumeric &&
            (cutoff.map {time > $0} ?? true) && (latest.map {time >= $0} ?? true)
        }
        mutating func retire() {
            generation &+= 1
            if let high = recentHigh {retired = max(retired ?? high,high)}
            recentHigh = nil
        }
    }
    private let owner = UUID()
    private let state = OSAllocatedUnfairLock(initialState:State())
    public init() {}

    @discardableResult public func advance(after time:CMTime) -> Bool {
        state.withLock { s in
            guard !s.stopped, time.isNumeric, s.cutoff.map({time >= $0}) ?? true else {return false}
            s.retire()
            s.cutoff = time
            return true
        }
    }

    /// Distinct lookup identities permit overlapping asynchronous
    /// lookups. A late completion cannot reopen an unrelated lookup.
    public func beginLookup() -> UUID? {
        state.withLock { s in
            guard !s.stopped else {return nil}
            let id = UUID()
            s.lookups.insert(id)
            s.generation &+= 1
            return id
        }
    }
    public func finishLookup(_ id:UUID) {
        state.withLock { s in
            if s.lookups.remove(id) != nil {s.generation &+= 1}
        }
    }
    public func reserve(_ time:CMTime) -> Permit? {
        state.withLock { s in
            guard s.allows(time) else {return nil}
            return Permit(owner:owner,generation:s.generation,presented:time)
        }
    }

    /// Supply a monotonically increasing picture timestamp when the
    /// transport provides one. Only its high-water mark is retained.
    @discardableResult public func commit(_ permit:Permit,pictureTime:Int64? = nil) -> Bool {
        state.withLock { s in
            guard permit.owner == owner, permit.generation == s.generation,
                  s.allows(permit.presented) else {return false}
            if let t = pictureTime {
                guard t > 0, s.retired.map({t > $0}) ?? true,
                      s.recentHigh.map({t > $0}) ?? true else {return false}
                s.recentHigh = t
            }
            s.latest = permit.presented
            return true
        }
    }
    public func stop() {
        state.withLock { s in
            s.stopped = true
            s.retire()
            s.lookups.removeAll()
        }
    }
}
