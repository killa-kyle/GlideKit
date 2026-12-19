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

    private let refresh:Refresh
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
    public var pending:Bool {worker != nil || dirty != nil || failure != nil}

    public init(refresh:@escaping Refresh) {self.refresh = refresh}

    /// May arrive before the first signal or while the previous send unwinds.
    /// Use unique local IDs even for providers with continuous input.
    public func open(_ permit:Permit) {
        guard !closed, !finishing, failure == nil else {return}
        guard available == nil, opened.insert(permit).inserted else {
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
        if dirty == nil {dirty = .now}
        if !finishing {schedule()}
        return true
    }

    private func schedule() {
        guard worker == nil, dirty != nil, available != nil else {return}
        worker = Task { @MainActor [weak self] in
            guard let self else {return}
            defer {worker = nil}
            while !closed, failure == nil, let start = dirty, let permit = available {
                dirty = nil
                available = nil
                do {
                    try Task.checkCancellation()
                    let result = try await refresh(permit)
                    try Task.checkCancellation()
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
        if dirty != nil {throw Failure.unsent}
    }

    public func cancel() {
        closed = true
        available = nil
        worker?.cancel()
    }
}
