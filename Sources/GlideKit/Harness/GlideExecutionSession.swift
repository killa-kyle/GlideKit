import Foundation
import os

public enum GlideExecutionEvent: Sendable {
    case toolStarted(GlideToolCall)
    case toolFinished(GlideToolCall, GlideToolResult, Duration)
}

/// Persistent host state. The owner streams one batch at a time, interrupts
/// synchronously, then drains the retired batch before observing a new goal.
public final class GlideExecutionSession: Sendable {
    private let executor: any GlideToolExecutor
    private let interruption: GlideInterruption
    private struct Recovery {
        var dispatched = false
        var deadline: ContinuousClock.Instant?
    }
    private let recovery = OSAllocatedUnfairLock(initialState: Recovery())

    public init(executor: any GlideToolExecutor, interruption: GlideInterruption = GlideInterruption()) {
        self.executor = executor
        self.interruption = interruption
    }

    public func interrupt() { interruption.interrupt() }
    public var interruptedMutation: Bool { recovery.withLock { $0.dispatched } }
    public var settleUntil: ContinuousClock.Instant? { recovery.withLock { $0.deadline } }

    public func noteInterruptedMutation(settle: Bool = true) {
        recovery.withLock {
            $0.dispatched = true
            if settle { $0.deadline = ContinuousClock.now.advanced(by: .milliseconds(250)) }
        }
    }

    public func clearInterruption() { recovery.withLock { $0 = Recovery() } }

    public func begin(available: Set<String>? = nil, observationsOnly: Bool = false,
                      terminalName: String? = nil,
                      onEvent: @escaping @Sendable (GlideExecutionEvent) -> Void = { _ in }) -> GlideExecutionBatch {
        let reads = Set(executor.tools.filter(\.isReadOnly).map(\.name))
        return GlideExecutionBatch(executor: executor, readOnlyNames: available.map(reads.intersection) ?? reads,
                            observationsOnly: observationsOnly, terminalName: terminalName,
                            ticket: interruption.ticket(), onEvent: onEvent)
    }

    public func drain(_ batch: GlideExecutionBatch) async -> [(GlideToolCall, GlideToolResult)] {
        let completed = await batch.cancelAndDrainCompleted()
        if await batch.dispatchedMutation { noteInterruptedMutation() }
        return completed
    }
}

/// Executes tool calls for one streaming model response.
/// Adjacent read-only calls run concurrently for low latency; mutating calls
/// drain prior reads and execute strictly serially, halting the batch on error.
public actor GlideExecutionBatch {
    private let executor: any GlideToolExecutor
    private let readOnlyNames: Set<String>
    public nonisolated let ticket: GlideInterruption.Ticket
    private let onEvent: @Sendable (GlideExecutionEvent) -> Void

    private var seen = Set<String>()
    private var results: [String: GlideToolResult] = [:]
    private var executedPairs: [(GlideToolCall, GlideToolResult)] = []
    private var orderedCalls: [GlideToolCall] = []

    /// Unlike the executed-only drain, a replay must also account for withheld
    /// calls. Preserve input order even when concurrent reads finish out of order.
    public func replayReceipts() -> [(GlideToolCall, GlideToolResult)] {
        orderedCalls.compactMap { call in results[call.id].map { (call, $0) } }
    }

    private var inFlightReads: [Task<Void, Never>] = []
    private var continuation: AsyncStream<GlideToolCall>.Continuation?
    private var pendingStream: AsyncStream<GlideToolCall>?
    private var worker: Task<Void, Never>?
    private var halted = false
    public private(set) var dispatchedMutation = false
    private var writesBlocked = false
    private let observationsOnly: Bool
    private let terminalName: String?

    init(
        executor: any GlideToolExecutor,
        readOnlyNames: Set<String>,
        observationsOnly: Bool = false,
        terminalName: String? = nil,
        ticket: GlideInterruption.Ticket,
        onEvent: @escaping @Sendable (GlideExecutionEvent) -> Void
    ) {
        self.executor = executor
        self.readOnlyNames = readOnlyNames
        self.observationsOnly = observationsOnly
        self.terminalName = terminalName
        self.ticket = ticket
        self.onEvent = onEvent

        let (stream, cont) = AsyncStream<GlideToolCall>.makeStream()
        self.continuation = cont
        self.pendingStream = stream
    }

    private func ensureWorker() {
        guard worker == nil, let stream = pendingStream else { return }
        pendingStream = nil
        worker = Task {
            for await call in stream {
                await self.dispatch(call)
            }
            await self.drainReads()
        }
    }

    public func enqueue(_ call: GlideToolCall) {
        ensureWorker()
        guard seen.insert(call.id).inserted else { return }
        continuation?.yield(call)
    }

    public func enqueueIfMissing(_ call: GlideToolCall) {
        enqueue(call)
    }

    private func drainReads() async {
        let tasks = inFlightReads
        inFlightReads.removeAll()
        for t in tasks { await t.value }
    }

    private func dispatch(_ call: GlideToolCall) async {
        if call.name == terminalName {
            halted = true
            return
        }
        orderedCalls.append(call)
        let interruptedNow = Task.isCancelled || (try? ticket.check()) == nil
        // An ordinary input failure invalidates dependent mutations, but
        // independent observations still give the next decision fresh evidence.
        let readOnly = readOnlyNames.contains(call.name)
        if halted || interruptedNow || ((writesBlocked || observationsOnly) && !readOnly) {
            if interruptedNow { halted = true }
            results[call.id] = GlideToolResult(
                callID: call.id,
                output: halted
                    ? "Interrupted before execution."
                    : "Skipped. Reassess earlier results before issuing more input.",
                isError: true,
                interrupted: halted, skipped: true
            )
            return
        }

        if readOnly {
            let exec = executor
            let tkt = ticket
            let emit = onEvent
            let task = Task {
                let start = ContinuousClock.now
                emit(.toolStarted(call))
                let res = await exec.execute(call, ticket: tkt)
                let elapsed = start.duration(to: .now)
                emit(.toolFinished(call, res, elapsed))
                self.recordResult(call, res)
            }
            inFlightReads.append(task)
            return
        }

        // A concurrent observation may have invalidated this write while
        // it was waiting. Check again after all read receipts arrive.
        await drainReads()
        if writesBlocked && !halted && !Task.isCancelled && (try? ticket.check()) != nil {
            results[call.id] = GlideToolResult(callID: call.id,
                output: "Skipped. Reassess the fresh observation before issuing more input.", isError: true, skipped: true)
            return
        }
        if halted || Task.isCancelled || (try? ticket.check()) == nil {
            halted = true
            results[call.id] = GlideToolResult(
                callID: call.id,
                output: "Interrupted before execution.",
                isError: true,
                interrupted: true, skipped: true
            )
            return
        }

        let start = ContinuousClock.now
        onEvent(.toolStarted(call))
        dispatchedMutation = true
        let result = await executor.execute(call, ticket: ticket)
        let elapsed = start.duration(to: .now)
        onEvent(.toolFinished(call, result, elapsed))
        recordResult(call, result)
    }

    private func recordResult(_ call: GlideToolCall, _ result: GlideToolResult) {
        results[call.id] = result
        executedPairs.append((call, result))
        if result.interrupted { halted = true }
        if result.requiresReplan || result.isError { writesBlocked = true }
    }

    public func finish() async -> [String: GlideToolResult] {
        continuation?.finish()
        continuation = nil
        await worker?.value
        worker = nil
        await drainReads()
        return results
    }

    public func cancelAndDrainCompleted() async -> [(GlideToolCall, GlideToolResult)] {
        halted = true
        continuation?.finish()
        continuation = nil
        for t in inFlightReads { t.cancel() }
        await worker?.value
        worker = nil
        await drainReads()
        return executedPairs
    }
}
