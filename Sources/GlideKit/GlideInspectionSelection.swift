import Foundation

/// One goal-only selection pass. A name is a request for an independent
/// read, never authority to capture, activate, or type. Consume serially and
/// bind each result to the host's current grant and observation.
@MainActor public final class GlideInspectionSelection {
    public enum Failure:Error {case concurrentRead, inconsistentPrefix}
    private let stream:AsyncThrowingStream<String,Error>
    private let producer:Task<Void,Never>
    private let sink:AsyncThrowingStream<String,Error>.Continuation
    private var receiving = false
    public var finishedAt:ContinuousClock.Instant? {timing.end}
    private final class Timing {var end:ContinuousClock.Instant?}
    private let timing:Timing

    /// The provider must emit each requested name once and check cancellation
    /// during generation. Never forward partial names to the host.
    public init(generate:@escaping @Sendable (@Sendable (String) -> Void) async throws -> Void) {
        let (stream,sink) = AsyncThrowingStream<String,Error>.makeStream()
        let timing = Timing()
        self.stream = stream
        self.sink = sink
        self.timing = timing
        producer = Task {
            do {
                try Task.checkCancellation()
                try await generate {sink.yield($0)}
                timing.end = .now
                sink.finish()
            } catch {
                timing.end = .now
                sink.finish(throwing:error)
            }
        }
    }

    public func next() async throws -> String? {
        guard !receiving else {throw Failure.concurrentRead}
        receiving = true
        defer {receiving = false}
        try Task.checkCancellation()
        guard !producer.isCancelled else {throw CancellationError()}
        var iterator = stream.makeAsyncIterator()
        let name = try await withTaskCancellationHandler(operation:{
            try await iterator.next()
        },onCancel:{[producer] in producer.cancel()})
        try Task.checkCancellation()
        guard !producer.isCancelled else {throw CancellationError()}
        return name
    }

    public func cancel() {
        producer.cancel()
        sink.finish(throwing:CancellationError())
    }
    deinit {producer.cancel()}
}
