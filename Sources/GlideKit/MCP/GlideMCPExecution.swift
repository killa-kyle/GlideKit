import Foundation
#if SWIFT_PACKAGE
import GlideHarness
#endif

/// One active MCP request per connection. Keep native arguments, progress
/// callbacks and image buffers typed, passing only their handle to the batch.
@MainActor
final class GlideMCPExecution {
    private final class Request {
        let id = UUID().uuidString
        let invoke: @MainActor () async -> GlideReceipt
        var result: GlideReceipt?
        init(_ invoke: @escaping @MainActor () async -> GlideReceipt) { self.invoke = invoke }
    }

    @MainActor private final class Bridge: GlideToolExecutor {
        nonisolated var tools: [GlideToolDefinition] { [] }
        let scheduler = GlideCommandScheduler(capacity: 0)
        var active: Request?

        func execute(_ call: GlideToolCall, ticket: GlideInterruption.Ticket) async -> GlideToolResult {
            guard let request = active, request.id == call.id else {
                return .init(callID: call.id, output: "Expired request", isError: true)
            }
            do {
                try await scheduler.withLease {
                    try ticket.check()
                    // A late cancellation invalidates the lease, but cannot
                    // erase an actual native receipt or cause a redispatch.
                    request.result = await request.invoke()
                }
            } catch {
                request.result?.interrupted = true
            }
            guard let receipt = request.result else {
                return .init(callID: call.id, output: "Stopped", isError: true, interrupted: true, skipped: true)
            }
            return receipt.toolResult(callID: call.id)
        }
    }

    private let bridge = Bridge()
    private lazy var session = GlideExecutionSession(executor: bridge)

    func interrupt() {
        session.interrupt()
        bridge.scheduler.cancelAll()
    }

    func run(_ name: String, _ operation: @escaping @MainActor () async -> GlideReceipt) async -> GlideReceipt {
        guard !Task.isCancelled else { return .init("stopped", "Cancelled before dispatch.", reason: "cancelled_before_dispatch", interrupted: true) }
        guard bridge.active == nil else { return .init("busy", "Another request is active.") }
        let request = Request(operation)
        bridge.active = request
        defer { bridge.active = nil }
        let current = session
        current.clearInterruption()
        let batch = current.begin()
        await withTaskCancellationHandler {
            await batch.enqueue(.init(id: request.id, name: name, arguments: Data()))
            _ = await batch.finish()
        } onCancel: {
            current.interrupt()
            Task { @MainActor [weak self] in
                // A late cancellation must never abort the next command.
                guard let self, self.bridge.active === request else { return }
                self.bridge.scheduler.cancelAll()
            }
        }
        if Task.isCancelled { request.result?.interrupted = true }
        return request.result ?? .init("stopped", "Cancelled before dispatch.", reason: "cancelled_before_dispatch", interrupted: true)
    }
}
