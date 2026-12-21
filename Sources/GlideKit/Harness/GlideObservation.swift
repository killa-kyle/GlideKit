import Foundation

/// One clock per session. Retain only the stamps needed by outstanding decisions.
/// Equality of stamps alone never authorizes input.
public struct GlideObservationClock {
    private let session = UUID()
    private var serial: UInt64 = 0
    public init() {}
    public mutating func observe(target: UUID, overlay: GlideOverlay? = nil) -> GlideObservation {
        serial += 1
        return GlideObservation(id:UUID(),session:session, sequence:serial, target:target, overlay:overlay)
    }
}

public enum GlideOverlay: String, Codable, Sendable {
    case menu, sheet, dialog, popover
}

public struct GlideObservation: Codable, Sendable, Equatable {
    public let id: UUID
    public let session: UUID
    public let sequence: UInt64
    public let target: UUID
    public let overlay: GlideOverlay?
    public enum Change: String, Codable, Sendable {
        case stale, targetChanged, obstructed, contentChanged, layoutChanged, repaint, unchanged
    }
    /// Compare observations in capture order. A repaint requires new visual
    /// grounding. It may preserve semantic context for a fresh decision.
    public func compare(to next: Self, sameContent: Bool, sameLayout: Bool, samePixels: Bool) -> Change {
        guard session == next.session, next.sequence > sequence else {return .stale}
        guard target == next.target else {return .targetChanged}
        guard overlay == nil, next.overlay == nil else {return .obstructed}
        guard sameContent else {return .contentChanged}
        guard sameLayout else {return .layoutChanged}
        return samePixels ? .unchanged : .repaint
    }
}

/// Audio-thread cancellation does not wait for recognition or the main actor.
/// Check immediately before each input. Always release held keys and buttons.
public final class GlideInterruption: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var onset:ContinuousClock.Instant?
    public var lastInterruption:ContinuousClock.Instant? {lock.withLock {onset}}
    public init() {}
    public struct Ticket: Sendable {
        fileprivate let owner: GlideInterruption
        fileprivate let generation: UInt64
        /// Serialize one short, synchronous post with cancellation. Never hold
        /// this lock across waits, Accessibility reads or a nested ticket check.
        public func post(_ operation: () -> Void) throws {
            try Task.checkCancellation()
            try owner.lock.withLock {
                guard owner.generation == generation else {throw CancellationError()}
                operation()
            }
        }
        // Invalidate this exact generation and obtain its successor atomically.
        // A concurrent voice onset must win on either side of this operation.
        @_spi(Execution) public func supersede() -> Ticket? {
            owner.lock.withLock {
                guard owner.generation == generation else {return nil}
                owner.generation &+= 1
                return Ticket(owner:owner,generation:owner.generation)
            }
        }
        @_spi(Execution) public var isCurrent:Bool {owner.lock.withLock {owner.generation == generation}}
        public func check() throws {
            try Task.checkCancellation()
            guard owner.lock.withLock({owner.generation == generation}) else {throw CancellationError()}
        }
    }
    public func ticket() -> Ticket {lock.withLock {Ticket(owner:self,generation:generation)}}
    public func interrupt() {
        let now = ContinuousClock.now
        lock.withLock {generation &+= 1; onset = now}
    }
}

/// A newly inspected frame can accompany the very next planning request.
/// Hosts must verify live identity and sharing before use, retire on input,
/// and revalidate after inference. This never authorizes input.
public struct GlidePlanningFrame {
    /// Snapshot before starting asynchronous AX or pixel acquisition.
    /// Retiring an empty slot also invalidates work still being encoded.
    public struct Fence: Equatable, Sendable {
        fileprivate let id: UUID
    }
    public private(set) var fence = Fence(id:UUID())
    private var retiredThrough: ContinuousClock.Instant?
    private var pending: (GlideObservation, ContinuousClock.Instant)?
    public init() {}

    public mutating func register(_ observation: GlideObservation, captured: ContinuousClock.Instant) {
        register(observation,captured:captured,under:fence)
    }

    @discardableResult public mutating func register(_ observation: GlideObservation,
        captured: ContinuousClock.Instant, under submission: Fence) -> Bool {
        guard submission == fence, captured <= .now,
              retiredThrough.map({captured > $0}) ?? true,
              pending.map({captured > $0.1}) ?? true else {return false}
        pending = (observation, captured)
        return true
    }

    public mutating func retire() {
        if let time = pending?.1 {retiredThrough = time}
        pending = nil
        fence = Fence(id:UUID())
    }

    public mutating func take(_ observation: GlideObservation, captured: ContinuousClock.Instant,
                              now: ContinuousClock.Instant = .now) -> Bool {
        defer { retire() }
        guard let (stamp,time) = pending, stamp == observation, stamp.overlay == nil,
              time == captured, time <= now else { return false }
        return time.duration(to:now) <= .milliseconds(250)
    }
}
