import Foundation

/// A turn adapter can retire obsolete inference on evidence of a real change.
/// This cancels only generation. It never posts input or releases a user stop.
@MainActor public final class GlideInferenceWatch {
    public enum Failure:Error {case superseded, reused}
    private var started = false
    private var retire:(()->Void)?
    private var confirmation:Task<Void,Never>?
    public private(set) var superseded = false
    public private(set) var samples = 0

    private var lastSample = ContinuousClock.now
    private var sampling = false
    private var sampleError:Error?

    public init() {}

    /// A stalled event source must not leave the provider blind. Run one
    /// refresh at a time, and join any in-flight recovery before dispatch.
    private func monitor(_ interval:Duration, refresh:@escaping @MainActor () async throws -> Void) async {
        while retire != nil, !Task.isCancelled, !superseded {
            let due = lastSample.advanced(by:interval)
            do {try await Task.sleep(until:due,clock:.continuous)} catch {return}
            guard retire != nil, !Task.isCancelled, !superseded else {return}
            guard lastSample.advanced(by:interval) <= .now else {continue}
            sampling = true
            defer {sampling = false;lastSample = .now}
            do {try await refresh()}
            catch {sampleError = error;retire?();return}
        }
    }

    /// Matching samples cancel a transient mismatch. Recheck against the
    /// original source after a short interval, even if no more events arrive.
    public func observe(changed:Bool, after delay:Duration = .milliseconds(90),
                        confirm:@escaping @MainActor () -> Bool) {
        guard retire != nil, !superseded else {return}
        lastSample = .now
        samples += 1
        guard changed else {confirmation?.cancel();confirmation = nil;return}
        guard confirmation == nil else {return}
        confirmation = Task { [weak self] in
            do {try await Task.sleep(for:delay)} catch {return}
            guard let self, !Task.isCancelled else {return}
            self.confirmation = nil
            guard self.retire != nil, confirm() else {return}
            self.superseded = true
            self.retire?()
        }
    }

    public func run<Value>(quietAfter interval:Duration = .milliseconds(250),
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
        defer {retire = nil; confirmation?.cancel();confirmation = nil}
        lastSample = .now
        let monitor = refresh.map { read in
            Task { @MainActor in await self.monitor(max(interval,.milliseconds(1)),refresh:read) }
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
