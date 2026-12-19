import Foundation

/// Start a provider while input is in flight. The provisional generation
/// cannot produce a command. Only the acknowledged replacement can return.
/// The adapter must report lifecycle events in wire order and bind each
/// acknowledgment to its submitted update, as GlideResponseSteering does.
@MainActor public final class GlideExecutionInference<Value:Sendable> {
    public enum Failure:Error { case superseded, unconfirmed }
    private let events:AsyncStream<GlideResponseSteering.Event>
    private let writer:AsyncStream<GlideResponseSteering.Event>.Continuation
    private let worker:Task<Value,Error>
    private var consumed = false

    public init(start:@escaping @MainActor (@escaping GlideResponseSteering.Observer) async throws -> Value) {
        let (events,writer) = AsyncStream<GlideResponseSteering.Event>.makeStream()
        self.events = events
        self.writer = writer
        worker = Task {
            defer {writer.finish()}
            try Task.checkCancellation()
            return try await start { event in writer.yield(event) }
        }
    }

    public func cancel() {
        consumed = true
        worker.cancel()
        writer.finish()
    }

    deinit {worker.cancel();writer.finish()}

    public func verify(send:@MainActor (UUID) async throws -> Void) async throws -> Value {
        guard !consumed else {throw Failure.superseded}
        consumed = true
        var parent:UUID?, successor:UUID?
        var acknowledged = false, retired = false, completed = false
        var admitted = false
        defer {if !admitted {cancel()}}
        for await event in events {
            try Task.checkCancellation()
            guard !completed else {throw Failure.unconfirmed}
            switch event {
            case .started(let id) where parent == nil:
                parent = id
                try await send(id)
            case .queued(let id) where id == parent && !acknowledged && successor == nil:
                acknowledged = true
            case .retired(let id) where id == parent && !retired:
                retired = true
            case .started(let id) where acknowledged && retired && successor == nil && id != parent:
                successor = id
            case .completed(let id) where id == successor:
                completed = true
            default: throw Failure.unconfirmed
            }
        }
        try Task.checkCancellation()
        guard completed else {throw Failure.unconfirmed}
        let value = try await worker.value
        try Task.checkCancellation()
        admitted = true
        return value
    }
}

extension GlideExecutionPreview {
    /// Downsample off the input lane. Authority must be rechecked after this await.
    public func encodedJPEG() async -> Data? {
        await Task.detached(priority:.utility) {GlideDuplexEngine.encodePreview(image)}.value
    }
}
