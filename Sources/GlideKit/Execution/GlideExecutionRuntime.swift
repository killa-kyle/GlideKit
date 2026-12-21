#if SWIFT_PACKAGE
@_spi(Execution) import GlideHarness
#endif
import Foundation

/// A persistent execution owner. The adapter supplies the action vocabulary
/// and native executor. No model, app name or task format is required.
@MainActor public final class GlideExecutionRuntime {
    public enum Event:Sendable {
        case ready(UUID)
        case result(GlideCommandResult)
    }
    public enum Failure:Error {case reusedBatch, incompleteBatch}
    public let state = GlideExecutionState()
    private let scheduler = GlideCommandScheduler()
    private let interruption:GlideInterruption
    private let fence: @MainActor (Bool) -> Void
    public var isRunning:Bool {scheduler.isRunning}
    public var waitingCount:Int {scheduler.waitingCount}
    public var isInspecting:Bool {scheduler.isInspecting}

    /// The fence invalidates speculative observations on entry and requests
    /// a fresh observation on exit, including after a partial delivery.
    public init(interruption:GlideInterruption = GlideInterruption(),
                fence:@escaping @MainActor (Bool)->Void = {_ in}) {
        self.interruption = interruption
        self.fence = fence
    }

    func streamTicket() -> GlideInterruption.Ticket {interruption.ticket()}

    // A retiring stream must not cancel a newer steering generation.
    func interrupt(ifCurrent ticket:GlideInterruption.Ticket) {
        if ticket.isCurrent {interrupt()}
    }

    func cancelPlan(_ ticket:GlideInterruption.Ticket) -> GlideInterruption.Ticket? {
        guard let next = ticket.supersede() else {return nil}
        state.steer()
        scheduler.cancelAll()
        return next
    }

    public func interrupt() {
        state.steer()
        interruption.interrupt()
        scheduler.cancelAll()
    }

    /// Independent single-flight inspection. Cancellation retires late reads.
    public func observe<T>(timeout:Duration = .seconds(3),
                           _ read:@escaping @MainActor () async throws -> T) async throws -> T {
        try await scheduler.withInspection(timeout:timeout,read)
    }

    /// Independent read request. A retired read still owes a terminal receipt.
    /// A successful capture is evidence only and never acquires a mutation lease.
    public func inspect<T>(id:UUID, timeline:GlideDeliveryTimeline, target:String? = nil, timeout:Duration = .seconds(3),
                           onState:@escaping @MainActor (GlideDeliveryTimeline.Inspection) -> Void = {_ in},
                           validate:@escaping @MainActor () throws -> Void = {},
                           _ read:@escaping @MainActor () async throws -> T) async throws -> T {
        let ticket = interruption.ticket()
        func notify(_ phase:GlideDeliveryTimeline.Inspection) {
            onState(phase)
            timeline.inspection(id,phase)
        }
        notify(.started)
        do {
            try ticket.check()
            try validate()
            let value = try await scheduler.withInspection(target:target,timeout:timeout) {
                try ticket.check()
                try validate()
                return try await read()
            }
            try ticket.check()
            try validate()
            notify(.succeeded)
            return value
        } catch {
            let outcome:GlideDeliveryTimeline.Inspection
            if error is CancellationError || !ticket.isCurrent || Task.isCancelled {outcome = .retired}
            else if let reason = error as? GlideCommandScheduler.InspectionError {
                outcome = reason == .pending ? .pending : .timeout
            } else {outcome = .failed}
            notify(outcome)
            throw error
        }
    }

    /// Serialize legacy single operations with command batches.
    public func withLease<T>(_ body:@escaping @MainActor () async throws -> T) async throws -> T {
        try await scheduler.withLease(body)
    }

    /// Schedule any host-defined action type. Use ticket.post for each
    /// synchronous input event and markIssued immediately on delivery.
    @discardableResult
    public func submit<Command>(_ commands:[Command],ticket:GlideInterruption.Ticket? = nil,
        settle:@escaping @MainActor (Int,Command) async throws -> Void = {_,_ in},
        onEvent:@escaping @MainActor (Event)->Void = {_ in},
        dispatch:@escaping @MainActor (Command,GlideCommandBatch.Attempt,GlideInterruption.Ticket) async throws -> Void
    ) async throws -> [GlideCommandResult] {
        let batch = GlideCommandBatch(commands:commands)
        return try await execute([batch],ticket:ticket,onEvent:onEvent) {ticket in
            try await batch.perform(commands,ticket:ticket,dispatch:{command,attempt in
                attempt.beginDispatch()
                try await dispatch(command,attempt,ticket)
            },settle:settle)
            return batch.results()
        }
    }

    /// A sequence may span multiple windows. Claim every segment together
    /// before queueing. The adapter completes each ID once in order and checks
    /// the ticket at each native post. Only the outer operation owns the lease.
    public func execute<T>(_ batches:[GlideCommandBatch], ticket:GlideInterruption.Ticket? = nil,
                           onEvent:@escaping @MainActor (Event)->Void = {_ in},
                           _ body:@escaping @MainActor (GlideInterruption.Ticket) async throws -> T) async throws -> T {
        guard Set(batches.map(ObjectIdentifier.init)).count == batches.count,
              batches.allSatisfy({!$0.claimed && $0.results().isEmpty}) else {throw Failure.reusedBatch}
        let guardTicket = ticket ?? interruption.ticket()
        state.claim(batches.reduce(0) {$0 + $1.ids.count})
        for batch in batches {
            batch.claimed = true
            batch.emit = { [state] receipt in
                state.complete()
                onEvent(.result(receipt))
            }
        }
        defer {
            for batch in batches {
                batch.skipRemaining()
                batch.emit = nil
            }
        }
        for batch in batches {for id in batch.ids {onEvent(.ready(id))}}
        return try await scheduler.withLease { [self] in
            try guardTicket.check()
            state.begin()
            defer {state.end(); fence(false)}
            fence(true)
            try guardTicket.check()
            let value = try await body(guardTicket)
            try guardTicket.check()
            guard batches.allSatisfy({$0.completed == $0.ids.count}) else {throw Failure.incompleteBatch}
            return value
        }
    }
}
