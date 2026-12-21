import Foundation

public struct InspectionTimeout:LocalizedError {
    public init() {}
    public static let budget = Duration.seconds(3)
    public var errorDescription:String? {"No fresh window image arrived in time. Inspect again."}
}

/// A ScreenCaptureKit callback can outlive cancellation. Only this request's
/// continuation may receive the result. A late frame cannot reopen a review.
@MainActor public final class InspectionDeadline<Value> {
    private var completion:CheckedContinuation<Value,Error>?
    private var capture:Task<Void,Never>?
    private var timer:Task<Void,Never>?

    public static func run(until deadline:ContinuousClock.Instant = .now.advanced(by:InspectionTimeout.budget),
                    _ operation:@escaping @MainActor () async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else {throw InspectionTimeout()}
        let pending = InspectionDeadline()
        return try await withTaskCancellationHandler {
            let value = try await withCheckedThrowingContinuation { continuation in
                pending.completion = continuation
                pending.timer = Task {
                    do {try await Task.sleep(until:deadline,clock:.continuous)}
                    catch {return}
                    pending.finish(.failure(InspectionTimeout()))
                }
                pending.capture = Task {
                    do {
                        try Task.checkCancellation()
                        guard ContinuousClock.now < deadline else {throw InspectionTimeout()}
                        let frame = try await operation()
                        guard ContinuousClock.now < deadline else {throw InspectionTimeout()}
                        pending.finish(.success(frame))
                    } catch {
                        pending.finish(.failure(error))
                    }
                }
            }
            try Task.checkCancellation()
            return value
        } onCancel:{
            Task { @MainActor in pending.finish(.failure(CancellationError())) }
        }
    }

    private func finish(_ result:Result<Value,Error>) {
        guard let completion else {return}
        self.completion = nil
        timer?.cancel()
        timer = nil
        capture?.cancel()
        capture = nil
        completion.resume(with:result)
    }
}
