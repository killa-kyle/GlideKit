import Foundation

/// One pending read, with replaceable inference. Use only for complete,
/// independently answerable snapshots. This never schedules desktop input.
/// Supersession requests cancellation but does not wait for provider teardown.
@MainActor public final class GlideLatestRead<Value:Sendable> {
    public enum Failure:Error {case closed, reused}
    public typealias Read = @MainActor (UUID) async throws -> Value
    private var waiter:CheckedContinuation<Value,Error>?
    private var worker:Task<Void,Never>?
    private var started = false
    private var closed = false
    private var current:UUID?
    public private(set) var replacements = 0

    public init() {}

    /// Check this before forwarding any provisional progress to the host.
    public func accepts(_ id:UUID) -> Bool { !closed && current == id }

    public func run(_ read:@escaping Read) async throws -> Value {
        try Task.checkCancellation()
        guard !closed, !started else {throw Failure.reused}
        started = true
        let value:Value = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { sink in
                waiter = sink
                schedule(read)
            }
        } onCancel: {Task { @MainActor [weak self] in self?.cancel() }}
        try Task.checkCancellation()
        return value
    }

    public func replace(_ read:@escaping Read) throws {
        try Task.checkCancellation()
        guard waiter != nil, !closed else {throw Failure.closed}
        replacements += 1
        schedule(read)
    }

    private func schedule(_ read:@escaping Read) {
        let id = UUID()
        current = id
        worker?.cancel()
        worker = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let value = try await read(id)
                try Task.checkCancellation()
                self?.resolve(id,.success(value))
            } catch {self?.resolve(id,.failure(error))}
        }
    }

    private func resolve(_ id:UUID,_ result:Result<Value,Error>) {
        guard accepts(id) else {return}
        closed = true
        current = nil
        worker = nil
        waiter?.resume(with:result)
        waiter = nil
    }

    public func cancel() {
        closed = true
        current = nil
        worker?.cancel()
        worker = nil
        waiter?.resume(throwing:CancellationError())
        waiter = nil
    }
}
