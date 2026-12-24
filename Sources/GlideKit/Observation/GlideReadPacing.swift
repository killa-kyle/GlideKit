import Foundation

/// A failed sample has a cost even when no frame was published.
/// AX notifications and video share the same retry window.
public struct GlideReadPacing {
    private var next: ContinuousClock.Instant?
    public init() {}
    public func ready(at now: ContinuousClock.Instant = .now) -> Bool {
        next.map { now >= $0 } ?? true
    }
    public mutating func finish(published: Bool, at now: ContinuousClock.Instant = .now) {
        next = now.advanced(by: .milliseconds(published ? 120 : 500))
    }
    public mutating func reset() { next = nil }
}
