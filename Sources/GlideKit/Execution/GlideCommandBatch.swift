import Foundation

/// Ordered delivery for one admitted batch. No action text or screen contents.
/// The client assigns identities before the first dispatch. A failed attempt
/// closes the batch, so later commands cannot start on a stale destination.
@MainActor public final class GlideCommandBatch {
    public enum Failure: Error {case outOfOrder}
    /// A held pointer gesture was released after its receiver changed.
    public struct DragContextChanged: LocalizedError {
        public init() {}
        public var errorDescription: String? {"The drag context changed during movement. The button was released."}
    }
    var claimed = false
    private(set) var verifiedPartial = false
    var emit:((GlideCommandResult)->Void)?
    public let ids:[UUID]
    public let ready:ContinuousClock.Instant
    public private(set) var completed = 0
    private var terminal:[GlideCommandResult] = []
    public var isClosed:Bool {terminal.count == ids.count}
    public var next:UUID? {isClosed ? nil : ids[terminal.count]}

    private let kinds:[GlideCommandKind?]
    public convenience init<Command>(commands:[Command], ready:ContinuousClock.Instant = .now) {
        self.init(kinds:commands.map { ($0 as? GlideIdentifiedCommand)?.commandKind },ready:ready)
    }

    public convenience init(count:Int, ready:ContinuousClock.Instant = .now) {
        self.init(kinds:Array(repeating:nil,count:max(0,count)),ready:ready)
    }

    public init(kinds:[GlideCommandKind?], ready:ContinuousClock.Instant = .now) {
        self.ready = ready
        self.kinds = kinds
        ids = kinds.indices.map {_ in UUID()}
    }

    private func ms(_ duration:Duration) -> Int64 {
        let parts = duration.components
        return max(0,Int64(clamping:Int128(parts.seconds)*1000 + Int128(parts.attoseconds)/1_000_000_000_000_000))
    }

    public func finish(_ id:UUID, status:GlideCommandResult.Status, issued:Bool,
                       start:ContinuousClock.Instant, elapsed:Duration) throws {
        guard id == next, status != .skipped else {throw Failure.outOfOrder}
        terminal.append(.init(id:id,kind:kinds[terminal.count],status:status,inputIssued:issued,captureToReadyMS:nil,
                              readyToStartMS:ms(ready.duration(to:start)),executionMS:ms(elapsed)))
        if status == .succeeded {completed += 1}
        if let last = terminal.last {emit?(last)}
        if status != .succeeded {skipRemaining()}
    }

    // Only the typed release error permits recovery. Require the complete
    // native ledger before keeping the parent channel open for a fresh frame.
    nonisolated static func interruptedDragPrefix(_ results:[GlideCommandResult],orderedIDs:[UUID]) -> Int? {
        guard results.map(\.id) == orderedIDs, Set(orderedIDs).count == orderedIDs.count else {return nil}
        let count = results.prefix {$0.status == .succeeded}.count
        guard count < results.count, results[count].status == .interrupted,
              results[count].inputIssued, results[count].kind == .drag || results[count].kind == .move,
              results.dropFirst(count+1).allSatisfy({$0.status == .skipped && !$0.inputIssued})
        else {return nil}
        return count
    }

    /// Track delivery even if a later part of this command throws.
    @MainActor public final class Attempt {
        public let id:UUID
        public let index:Int
        public private(set) var issued = false
        private(set) var started:ContinuousClock.Instant?
        fileprivate init(_ id:UUID,_ index:Int) {self.id = id; self.index = index}
        public func beginDispatch() {if started == nil {started = .now}}
        private var directInput = false
        private var nativeIDs = [UUID]()
        private var nativeResults = [GlideCommandResult]()
        public func markIssued() {issued = true;directInput = true}
        func recordNative(_ event:GlideExecutionRuntime.Event) {
            switch event {
            case .ready(let id): nativeIDs.append(id)
            case .result(let result):
                nativeResults.append(result)
                if result.inputIssued {issued = true}
            }
        }
        // Parent delivery stays truthful even if a later child could not post.
        // Only the complete ordered native ledger can disambiguate that failure.
        fileprivate var releasedDrag:Bool {
            issued && !directInput &&
                GlideCommandBatch.interruptedDragPrefix(nativeResults,orderedIDs:nativeIDs) != nil
        }
        fileprivate var verifiedPartial:Bool {
            guard issued, !directInput,
                  let prefix = GlideCommandBatch.recoveryPrefix(nativeResults,orderedIDs:nativeIDs)
            else {return false}
            return prefix > 0
        }
    }

    /// Execute arbitrary host primitives in order, with no implicit actions or
    /// inter-command delays. Settling is separate from successful delivery.
    /// Validate dependencies after the preceding receipt and before handing
    /// each command to the host. A thrown error records definite non-delivery
    /// for this attempt and skips the remaining commands.
    public func perform<Command>(_ commands:[Command],ticket:GlideInterruption.Ticket? = nil,
                                 validate:(Int) throws -> Void = {_ in},
                                 dispatch:(Command,Attempt) async throws -> Void,
                                 settle:(Int,Command) async throws -> Void = {_,_ in}) async throws {
        guard commands.count == ids.count, terminal.isEmpty else {throw Failure.outOfOrder}
        defer {skipRemaining()}
        for (index,command) in commands.enumerated() {
            try Task.checkCancellation()
            try ticket?.check()
            let id = ids[index]
            guard next == id else {throw Failure.outOfOrder}
            let attempt = Attempt(id,index)
            let entered = ContinuousClock.now
            func record(_ status:GlideCommandResult.Status) throws {
                try finish(id,status:status,issued:attempt.issued,start:attempt.started ?? entered,
                           elapsed:attempt.started?.duration(to:.now) ?? .zero)
            }
            do {
                try validate(index)
                try ticket?.check()
                try await dispatch(command,attempt)
            }
            catch {
                let cancelled = error is CancellationError || Task.isCancelled
                try record(cancelled || error is DragContextChanged ? .interrupted : .failed)
                verifiedPartial = !cancelled && (attempt.verifiedPartial ||
                    (error is DragContextChanged && attempt.releasedDrag))
                throw error
            }
            try record(.succeeded)
            try Task.checkCancellation()
            try ticket?.check()
            try await settle(index,command)
        }
    }

    /// Use only after the active executor has unwound. Idempotent for a
    /// previously closed batch, including cancellation before activation.
    public func skipRemaining() {
        while let id = next {
            terminal.append(.init(id:id,kind:kinds[terminal.count],status:.skipped,inputIssued:false,captureToReadyMS:nil,
                                  readyToStartMS:0,executionMS:0))
            if let last = terminal.last {emit?(last)}
        }
    }

    /// Number of completed commands before a definite non-delivery.
    /// A missing, interrupted or possibly issued attempt is never resumable.
    nonisolated public static func recoveryPrefix(_ results:[GlideCommandResult],
                                                   orderedIDs:[UUID]) -> Int? {
        let count = results.prefix { $0.status == .succeeded }.count
        guard results.map(\.id) == orderedIDs, Set(orderedIDs).count == orderedIDs.count,
              count < results.count, results[count].status == .failed, !results[count].inputIssued,
              results.dropFirst(count+1).allSatisfy({$0.status == .skipped && !$0.inputIssued})
        else {return nil}
        return count
    }

    public func results(captured:ContinuousClock.Instant? = nil) -> [GlideCommandResult] {
        guard let captured else {return terminal}
        let latency = ms(captured.duration(to:ready))
        return terminal.map { .init(id:$0.id,kind:$0.kind,status:$0.status,inputIssued:$0.inputIssued,
                                    captureToReadyMS:latency,readyToStartMS:$0.readyToStartMS,executionMS:$0.executionMS) }
    }
}
