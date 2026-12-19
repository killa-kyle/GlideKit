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
    public init(generate:@escaping @Sendable (@escaping @Sendable (String) -> Void) async throws -> Void) {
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

    public enum CollectionFailure:Error {case invalidScope, incomplete, unexpectedSource}
    private enum Step<Value:Sendable>:Sendable {
        case selected(String?)
        case result(String,Value)
    }
    private var collecting = false

    /// Start each independent read as soon as its name arrives. Return in
    /// selection order only after every required result and end of stream.
    /// No partial result escapes a failed pass. Revalidate before publishing.
    public func collect<Value:Sendable>(required:[String],
        inspect:@escaping @MainActor @Sendable (String) async throws -> Value) async throws -> [Value] {
        guard !collecting, !receiving else {throw Failure.concurrentRead}
        collecting = true
        defer {collecting = false}
        var missing = Set(required)
        guard !missing.isEmpty, missing.count == required.count, !missing.contains("") else {
            throw CollectionFailure.invalidScope
        }
        do {
            return try await withThrowingTaskGroup(of:Step<Value>.self) { group in
                var order = [String]()
                var results = [String:Value]()
                group.addTask { .selected(try await self.receive()) }
                while let step = try await group.next() {
                    try Task.checkCancellation()
                    guard !producer.isCancelled else {throw CancellationError()}
                    switch step {
                    case .selected(nil):
                        guard missing.isEmpty else {throw CollectionFailure.incomplete}
                    case .selected(let name?):
                        guard missing.remove(name) != nil else {throw CollectionFailure.unexpectedSource}
                        order.append(name)
                        group.addTask {
                            try Task.checkCancellation()
                            return .result(name,try await inspect(name))
                        }
                        group.addTask { .selected(try await self.receive()) }
                    case .result(let name,let value):
                        results.updateValue(value,forKey:name)
                    }
                }
                try Task.checkCancellation()
                return try order.map { name in
                    guard let value = results[name] else {throw CollectionFailure.incomplete}
                    return value
                }
            }
        } catch {
            cancel()
            throw error
        }
    }

    public func next() async throws -> String? {
        guard !collecting else {throw Failure.concurrentRead}
        return try await receive()
    }

    private func receive() async throws -> String? {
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
