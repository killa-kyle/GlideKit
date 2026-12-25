import Foundation

/// Single-consumer wakeup. Callers check their state and wait on the same
/// actor, so a callback cannot arrive between the check and registration.
@MainActor public final class TurnSignal {
    public init() {}
    private var waiter:CheckedContinuation<Void,Never>?
    private var timeout:Task<Void,Never>?
    private var generation = 0

    public func signal() {
        timeout?.cancel()
        timeout = nil
        let next = waiter
        waiter = nil
        next?.resume()
    }

    public func wait(until deadline:ContinuousClock.Instant) async throws {
        try Task.checkCancellation()
        precondition(waiter == nil)
        generation += 1
        let id = generation
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiter = continuation
                timeout = Task { [weak self] in
                    do {try await Task.sleep(until:deadline,clock:.continuous)} catch {return}
                    if self?.generation == id {self?.signal()}
                }
            }
        } onCancel: {
            Task { @MainActor in if self.generation == id {self.signal()} }
        }
        try Task.checkCancellation()
    }
}
