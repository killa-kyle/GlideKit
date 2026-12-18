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

    public init() {}

    /// Matching samples cancel a transient mismatch. Recheck against the
    /// original source after a short interval, even if no more events arrive.
    public func observe(changed:Bool, after delay:Duration = .milliseconds(90),
                        confirm:@escaping @MainActor () -> Bool) {
        guard retire != nil, !superseded else {return}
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

    public func run<Value>(_ generate:@escaping @MainActor () async throws -> Value) async throws -> Value {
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
        let result = await withTaskCancellationHandler {
            await request.result
        } onCancel: {request.cancel()}
        try Task.checkCancellation()
        if superseded {throw Failure.superseded}
        return try result.get()
    }
}
