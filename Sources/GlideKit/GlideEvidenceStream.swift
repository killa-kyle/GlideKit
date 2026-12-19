import Foundation

/// One decision, one set of jointly observed sources. The adapter supplies
/// a fresh permit whenever its provider can accept another update. The host
/// rechecks its grant and samples the entire set inside refresh. Never use
/// this for commands, audio or receipts. Those must be delivered in order.
@MainActor public final class GlideEvidenceStream<Permit:Hashable & Sendable> {
    /// Return resample only when the captured evidence already changed.
    /// No provider write may have occurred for unchanged or resample.
    public enum Result:Sendable {case sent, unchanged, resample}
    public enum Failure:Error {case closed, unsent, invalidPermit}
    public typealias Refresh = @MainActor (Permit) async throws -> Result

    /// Capture independently of transport readiness. The send closure must
    /// recheck live authority, identity and freshness immediately before I/O.
    public enum Preparation {case ready(Refresh), unchanged, resample}
    public typealias Prepare = @MainActor () async throws -> Preparation
    private let prepare:Prepare
    private let eager:Bool
    private var staged:(start:ContinuousClock.Instant,send:Refresh)?
    private var continuous = false
    public private(set) var preparedWhileWaiting = 0
    private var opened = Set<Permit>()
    private var available:Permit?
    private var dirty:ContinuousClock.Instant?
    private var worker:Task<Void,Never>?
    private var failure:Error?
    private var closed = false
    private var finishing = false
    public private(set) var signals = 0
    public private(set) var sent = 0
    public private(set) var unchanged = 0
    public private(set) var discarded = 0
    public private(set) var lastChangeToSend:Duration?
    public var pending:Bool {worker != nil || dirty != nil || staged != nil || failure != nil}

    public init(refresh:@escaping Refresh) {
        eager = false
        prepare = {.ready(refresh)}
    }

    public init(prepare:@escaping Prepare) {
        eager = true
        self.prepare = prepare
    }

    /// Only for adapters that accept repeated uploads on the same
    /// generation. Successor-based transports call open for each response.
    public func openContinuous(_ generation:Permit) {
        guard !closed, !finishing, failure == nil else {return}
        guard opened.isEmpty else {failure = Failure.invalidPermit;worker?.cancel();return}
        open(generation)
        continuous = true
    }

    /// May arrive before the first signal or while the previous send unwinds.
    /// Each single-use response ID must be unique.
    public func open(_ permit:Permit) {
        guard !closed, !finishing, failure == nil else {return}
        guard !continuous, available == nil, opened.insert(permit).inserted else {
            failure = Failure.invalidPermit
            worker?.cancel()
            return
        }
        available = permit
        schedule()
    }

    /// A signal during capture or upload always requires another sample.
    /// Repeated signals before the next sample share one observation.
    @discardableResult public func changed() -> Bool {
        guard !closed, failure == nil else {return false}
        signals += 1
        if let previous = staged {
            staged = nil
            discarded += 1
            dirty = previous.start
        }
        if dirty == nil {dirty = .now}
        if !finishing {schedule()}
        return true
    }

    private func schedule() {
        guard worker == nil, (dirty != nil && (eager || available != nil)) ||
              (staged != nil && available != nil) else {return}
        worker = Task { @MainActor [weak self] in
            guard let self else {return}
            defer {worker = nil}
            while !closed, failure == nil {
                do {
                    try Task.checkCancellation()
                    if staged == nil {
                        guard let start = dirty, eager || available != nil else {return}
                        dirty = nil
                        let preparation = try await prepare()
                        try Task.checkCancellation()
                        switch preparation {
                        case .unchanged:
                            unchanged += 1
                            continue
                        case .resample:
                            discarded += 1
                            dirty = start
                            if finishing {return}
                            await Task.yield()
                            continue
                        case .ready(let send):
                            // Repeated notices can describe the same edit.
                            // With a live permit the sender checks the capture
                            // immediately and dirty schedules another comparison.
                            // While waiting, replace the unsent sample instead.
                            if eager && available == nil && dirty != nil {
                                discarded += 1
                                dirty = start
                                if finishing {return}
                                await Task.yield()
                                continue
                            }
                            staged = (start,send)
                            if available == nil {preparedWhileWaiting += 1}
                        }
                    }
                    guard let (start,send) = staged, let permit = available else {return}
                    staged = nil
                    available = nil
                    let result = try await send(permit)
                    try Task.checkCancellation()
                    if continuous {available = permit}
                    switch result {
                    case .sent:
                        sent += 1
                        lastChangeToSend = start.duration(to:.now)
                    case .resample:
                        discarded += 1
                        dirty = start
                        if finishing {return}
                        if available == nil {available = permit}
                        await Task.yield()
                    case .unchanged:
                        unchanged += 1
                        if available == nil {available = permit}
                    }
                } catch {
                    if failure == nil {failure = error}
                }
            }
        }
    }

    /// Seal the provider side. Capture retries cannot outlive a decision.
    /// Subsequent change notifications still mark it stale.
    public func finish() async throws {
        finishing = true
        try await drain()
    }

    /// Wait for current work. The host must still validate
    /// live targets and check pending again after any further suspension.
    public func drain() async throws {
        while let task = worker {
            try Task.checkCancellation()
            await withTaskCancellationHandler {
                await task.value
            } onCancel: {task.cancel()}
        }
        try Task.checkCancellation()
        if closed {throw Failure.closed}
        if let failure {throw failure}
        if dirty != nil || staged != nil {throw Failure.unsent}
    }

    public func cancel() {
        closed = true
        staged = nil
        available = nil
        worker?.cancel()
    }
}
