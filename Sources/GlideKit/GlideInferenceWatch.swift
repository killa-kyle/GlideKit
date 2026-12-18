import Foundation

/// A turn adapter can retire obsolete inference on evidence of a real change.
/// This cancels only generation. It never posts input or releases a user stop.
@MainActor public final class GlideInferenceWatch {
    public enum Failure:Error {case superseded, reused}
    private var started = false
    private var retire:(()->Void)?
    private var confirmations:[UUID?:Task<Void,Never>] = [:]
    public private(set) var superseded = false
    public private(set) var samples = 0

    private var lastSample = ContinuousClock.now
    private var sampling = false
    private var sampleError:Error?

    public init() {}

    /// A stalled event source must not leave the provider blind. Run one
    /// refresh at a time, and join any in-flight recovery before dispatch.
    private func monitor(_ interval:Duration, maximum:Duration?, refresh:@escaping @MainActor () async throws -> Void) async {
        var lastRefresh = lastSample
        func deadline() -> ContinuousClock.Instant {
            let quiet = lastSample.advanced(by:interval)
            guard let maximum else {return quiet}
            return min(quiet,lastRefresh.advanced(by:max(.milliseconds(1),maximum)))
        }
        while retire != nil, !Task.isCancelled, !superseded {
            let due = deadline()
            do {try await Task.sleep(until:due,clock:.continuous)} catch {return}
            guard retire != nil, !Task.isCancelled, !superseded else {return}
            guard deadline() <= .now else {continue}
            sampling = true
            defer {sampling = false;lastSample = .now;lastRefresh = lastSample}
            do {try await refresh()}
            catch {sampleError = error;retire?();return}
        }
    }

    /// Matching samples cancel a transient mismatch. Recheck against the
    /// original source after a short interval, even if no more events arrive.
    /// Pass a stable source ID for each additional observed window. A
    /// matching scene can only dismiss a mismatch from that same source.
    public func observe(changed:Bool, source:UUID? = nil, after delay:Duration = .milliseconds(90),
                        confirm:@escaping @MainActor () -> Bool) {
        guard retire != nil, !superseded else {return}
        if source == nil {lastSample = .now}
        samples += 1
        guard changed else {confirmations.removeValue(forKey:source)?.cancel();return}
        guard confirmations[source] == nil else {return}
        confirmations[source] = Task { [weak self] in
            do {try await Task.sleep(for:delay)} catch {return}
            guard let self, !Task.isCancelled else {return}
            self.confirmations[source] = nil
            guard self.retire != nil, !self.superseded, confirm() else {return}
            self.superseded = true
            self.retire?()
        }
    }

    /// Set maximumRefreshInterval when the host must recheck state outside
    /// the scene stream (such as keyboard focus) even during continuous frames.
    /// The next interval starts after the previous refresh finishes.
    public func run<Value>(quietAfter interval:Duration = .milliseconds(250),
                           maximumRefreshInterval:Duration? = nil,
                           refresh:(@MainActor () async throws -> Void)? = nil,
                           _ generate:@escaping @MainActor () async throws -> Value) async throws -> Value {
        guard !started else {throw Failure.reused}
        started = true
        try Task.checkCancellation()
        let request = Task { @MainActor in
            // Close the cancellation window in the producer actor turn,
            // before the caller waiting on request.result can resume.
            defer {self.retire = nil}
            try Task.checkCancellation()
            return try await generate()
        }
        retire = {request.cancel()}
        defer {
            retire = nil
            for pending in confirmations.values {pending.cancel()}
            confirmations.removeAll()
        }
        lastSample = .now
        let monitor = refresh.map { read in
            Task { @MainActor in await self.monitor(max(interval,.milliseconds(1)),maximum:maximumRefreshInterval,refresh:read) }
        }
        let result = await withTaskCancellationHandler {
            let outcome = await request.result
            if !sampling {monitor?.cancel()}
            await monitor?.value
            return outcome
        } onCancel: {monitor?.cancel();request.cancel()}
        try Task.checkCancellation()
        if superseded {throw Failure.superseded}
        if let sampleError {throw sampleError}
        return try result.get()
    }
}
