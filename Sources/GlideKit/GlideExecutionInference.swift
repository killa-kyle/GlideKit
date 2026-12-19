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

    /// Each replacement gets one fresh upload permit. A later change may
    /// retire it in turn. No completion can outrun a pending observation.
    public func verify(updates:GlideEvidenceStream<UUID>? = nil, send:@MainActor (UUID) async throws -> Void) async throws -> Value {
        guard !consumed else {throw Failure.superseded}
        consumed = true
        var current:UUID?
        var seen = Set<UUID>()
        var replacements = 0
        var acknowledged = false, retired = false, completed = false
        var admitted = false
        defer {if !admitted {updates?.cancel(); cancel()}}
        for await event in events {
            try Task.checkCancellation()
            guard !completed else {throw Failure.unconfirmed}
            switch event {
            case .started(let id) where current == nil:
                current = id
                seen.insert(id)
                try await send(id)
            case .queued(let id) where id == current && !acknowledged:
                acknowledged = true
            case .retired(let id) where id == current && !retired:
                retired = true
            case .started(let id) where acknowledged && retired && seen.insert(id).inserted:
                replacements += 1
                guard replacements == 1 || updates != nil else {throw Failure.unconfirmed}
                current = id
                acknowledged = false
                retired = false
                updates?.open(id)
            case .completed(let id) where id == current && replacements > 0 && !acknowledged && !retired:
                completed = true
            default: throw Failure.unconfirmed
            }
        }
        try Task.checkCancellation()
        guard completed else {throw Failure.unconfirmed}
        try await updates?.finish()
        let value = try await worker.value
        guard !worker.isCancelled, updates?.pending != true,
              replacements == 1 + (updates?.sent ?? 0) else {throw Failure.unconfirmed}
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
