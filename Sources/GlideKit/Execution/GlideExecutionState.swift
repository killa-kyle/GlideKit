import Foundation

/// A runtime-local barrier between observation, mutation and steering.
/// A fresh timestamp proves ordering only. The host must still check the outcome.
@MainActor public final class GlideExecutionState {
    public enum Phase:Sendable { case idle, executing, awaitingCapture }
    public enum Admission:Sendable { case stale, provisional, current }
    public struct Stamp:Sendable,Hashable {
        fileprivate let owner:UUID
        public let epoch:UInt64
        public let revision:UInt64
        public let captured:ContinuousClock.Instant
        public let target:String
    }

    private let owner = UUID()
    private var latest = [String:ContinuousClock.Instant]()
    public private(set) var epoch:UInt64 = 0
    public private(set) var revision:UInt64 = 0
    public private(set) var captureAfter:ContinuousClock.Instant?
    public private(set) var phase:Phase = .idle
    public private(set) var pending = 0
    public private(set) var terminal = 0

    init() {}

    /// Call at acquisition, before asynchronous encoding or transport.
    public func stamp(target:String, captured:ContinuousClock.Instant = .now) -> Stamp {
        Stamp(owner:owner,epoch:epoch,revision:revision,captured:captured,target:target)
    }

    public func classify(_ frame:Stamp) -> Admission {
        guard frame.owner == owner, frame.epoch == epoch, frame.revision == revision,
              frame.captured <= .now, captureAfter.map({frame.captured > $0}) ?? true,
              latest[frame.target].map({frame.captured >= $0}) ?? true else {return .stale}
        return phase == .executing || pending > 0 ? .provisional : .current
    }

    /// Recheck after every suspension. A provisional sample can inform live
    /// steering but cannot satisfy a post-action capture request.
    @discardableResult public func admit(_ frame:Stamp) -> Admission {
        let result = classify(frame)
        if result == .current {
            latest[frame.target] = frame.captured
            phase = .idle
        }
        return result
    }

    func claim(_ count:Int) {pending += count}
    func complete() {pending -= 1; terminal += 1}
    func begin() {
        epoch &+= 1
        phase = .executing
    }
    func end() {
        retire()
        phase = .awaitingCapture
    }
    func steer() {
        revision &+= 1
        retire()
        if phase != .executing {phase = .awaitingCapture}
    }
    private func retire() {
        epoch &+= 1
        captureAfter = .now
        latest.removeAll(keepingCapacity:true)
    }
}
