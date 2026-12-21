import Foundation

/// One scheduler per native input owner. Mutations start in submission order.
/// Cancellation never retries input or transfers ownership before cleanup.
@MainActor
public final class GlideCommandScheduler {
    public enum AdmissionError: LocalizedError {
        case queueFull
        public var errorDescription: String? { "Another computer action is running." }
    }

    public enum InspectionError: String, LocalizedError {
        case pending = "inspection_pending"
        case timeout = "inspection_timeout"

        public var errorDescription: String? {
            switch self {
            case .pending: return "An inspection is already pending."
            case .timeout: return InspectionTimeout().errorDescription
            }
        }
    }

    private var inspections: [String:(id: UUID, cancel: () -> Void)] = [:]
    public var isInspecting: Bool { !inspections.isEmpty }

    /// Read-only work can overlap a command. Never reuse another caller's
    /// result, even when both requests appear to target the same window.
    /// Distinct explicit targets may overlap. An unscoped read stays exclusive.
    public func withInspection<T>(target: String? = nil, timeout: Duration = .seconds(3),
                                  _ read: @escaping @MainActor () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        let key = target ?? ""
        guard inspections.isEmpty || (!key.isEmpty && inspections[""] == nil && inspections[key] == nil) else { throw InspectionError.pending }
        let id = UUID()
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let task = Task { @MainActor in
            try await InspectionDeadline.run(until: deadline, read)
        }
        inspections[key] = (id, { task.cancel() })
        defer { if inspections[key]?.id == id { inspections[key] = nil } }
        return try await withTaskCancellationHandler {
            let result = await task.result
            try Task.checkCancellation()
            guard inspections[key]?.id == id else { throw CancellationError() }
            guard ContinuousClock.now < deadline else { throw InspectionError.timeout }
            do { return try result.get() }
            catch is InspectionTimeout { throw InspectionError.timeout }
        } onCancel: { task.cancel() }
    }

    /// Invalidate an obsolete read without cancelling unrelated input.
    public func cancelInspection() {
        let old = inspections
        inspections.removeAll()
        for job in old.values { job.cancel() }
    }

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private let capacity: Int?
    private var owner: UUID?
    private var cancelActive: (() -> Void)?
    private var waiters: [Waiter] = []
    private var epoch = UUID()

    public var waitingCount: Int { waiters.count }
    public var isRunning: Bool { owner != nil }

    /// The default accepts all submissions. Pass zero for a nonqueuing client.
    public init(capacity: Int? = nil) { self.capacity = capacity.map { max(0, $0) } }

    /// Retire the current generation, including an action selected but not yet
    /// resumed. New commands can queue immediately while the old task unwinds.
    public func cancelAll() {
        epoch = UUID()
        cancelInspection()
        let pending = waiters
        waiters.removeAll()
        cancelActive?()
        for waiter in pending { waiter.continuation.resume(throwing: CancellationError()) }
    }

    public func withLease<T>(_ operation: @escaping @MainActor () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        let id = UUID()
        let generation = epoch
        if owner == nil {
            owner = id
        } else {
            if let capacity, waiters.count >= capacity { throw AdmissionError.queueFull }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    waiters.append(Waiter(id: id, continuation: continuation))
                }
            } onCancel: {
                Task { @MainActor in self.cancelWaiting(id) }
            }
        }

        defer { release(id) }
        try Task.checkCancellation()
        guard generation == epoch else { throw CancellationError() }
        let task = Task { @MainActor in
            try Task.checkCancellation()
            return try await operation()
        }
        cancelActive = { task.cancel() }
        return try await withTaskCancellationHandler {
            let result = await task.result
            // A noncooperative native call can return after the turn ended.
            try Task.checkCancellation()
            guard generation == epoch else { throw CancellationError() }
            return try result.get()
        } onCancel: { task.cancel() }
    }

    private func release(_ id: UUID) {
        guard owner == id else { return }
        cancelActive = nil
        guard !waiters.isEmpty else { owner = nil; return }
        let next = waiters.removeFirst()
        owner = next.id
        next.continuation.resume()
    }

    private func cancelWaiting(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}
