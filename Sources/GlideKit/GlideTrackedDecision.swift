import Foundation

/// Track a complete, comparable snapshot, never an event or delta. A brief
/// departure and return to the submitted state needs no provider revision.
/// The terminal check ignores the settling interval and rejects any mismatch.
struct GlideSnapshotFilter<State:Equatable> {
    private(set) var submitted:State
    private var candidate:(value:State,since:ContinuousClock.Instant)?
    private let settle:Duration

    init(_ initial:State,settle:Duration) {
        submitted = initial
        self.settle = settle
    }

    mutating func changed(_ value:State,at now:ContinuousClock.Instant) -> Bool {
        guard value != submitted else {candidate = nil;return false}
        if candidate?.value != value {candidate = (value,now)}
        guard let since = candidate?.since, since.duration(to:now) >= settle else {return false}
        candidate = nil
        submitted = value
        return true
    }
}
