import Foundation

/// The engine chooses the next operation. The client owns observations,
/// review, execution and receipts. Sequence numbers never come from the model.
public struct GlideDecision: Codable, Equatable, Sendable {
    public static let actionLimit = 12
    /// Opt-in planner capacity. Native dispatch stays bounded by actionLimit.
    public static let planLimit = actionLimit * 3
    public enum Operation: String, Codable, Sendable { case inspect, open, act, done, blocked }
    public let operation: Operation
    public let app: String
    public let window: String
    public let actions: [String]
    public let message: String

    public init(operation: Operation, app: String = "", window: String = "",
                actions: [String] = [], message: String = "") {
        self.operation = operation
        self.app = app
        self.window = window
        self.actions = actions
        self.message = message
    }
}

public struct GlideEngineSession {
    public struct Turn: Equatable, Sendable {
        public let id: UUID
        public let number: UInt64
        public let observation: String
        public let prompt: String
        public let context: GlidePlanningContext?
    }
    public enum Failure: Error { case stale, exhausted, invalid, repeated }
    /// Local delivery evidence. Completion does not imply the desired UI outcome.
    public struct Receipt: Equatable {
        public let turnID: UUID
        public let number: UInt64
        public let decision: GlideDecision
        public let completed: Int?
        public let issued: Bool
        public let result: String
    }

    /// Content-free accounting for all local action slices since a host cursor.
    /// A complete delivery still requires independent outcome verification.
    public struct Delivery: Equatable, Sendable {
        public enum Ending: String, Sendable {
            case returnKey, escape, press, click, write, other, unknown, none
        }
        public let first: UInt64
        public let last: UInt64
        public let batches: Int
        public let completed: Int?
        public let admitted: Int
        public let ending: Ending

        public var summary: String {
            let count = completed.map(String.init) ?? "unknown"
            return "Input receipts #\(first)-#\(last) batches=\(batches) delivered=\(count)/\(admitted) last=\(ending.rawValue)"
        }
    }

    public func delivery(since cursor: Int) throws -> Delivery? {
        guard (0...receipts.count).contains(cursor) else {throw Failure.stale}
        let inputs = receipts.dropFirst(cursor).filter { $0.decision.operation == .act }
        guard let first = inputs.first, let last = inputs.last else {return nil}
        var ending = Delivery.Ending.none
        var completed = 0
        var uncertain = false
        for input in inputs {
            guard let count = input.completed else {
                if input.issued {uncertain = true; ending = .unknown}
                continue
            }
            completed += count
            guard count > 0 else {continue}
            let action = input.decision.actions[count-1]
            switch action {
            case "press return": ending = .returnKey
            case "press escape": ending = .escape
            default:
                if action.hasPrefix("press ") {ending = .press}
                else if action.hasPrefix("click ") {ending = .click}
                else if action.hasPrefix("fill ") || action.hasPrefix("type ") {ending = .write}
                else {ending = .other}
            }
        }
        return Delivery(first:first.number,last:last.number,batches:inputs.count,
                        completed:uncertain ? nil : completed,
                        admitted:inputs.reduce(0) { $0 + $1.decision.actions.count },ending:ending)
    }
    private let origin = ContinuousClock.now
    public private(set) var receipts: [Receipt] = []
    public let goal: String
    public private(set) var results: [String] = []
    private var sequence = GlideBatchSequence()
    private var pending: Turn?
    private var admitted: GlideDecision?
    private var previousInput: [String]?
    private var releasedDragTurn: UUID?
    private var reusedDrag = false
    private var finished = false

    private struct Continuation {
        let source: GlideObservation
        let remaining: GlideDecision
        let checkpoints: [Int]
        let number: UInt64
    }
    private var continuation: Continuation?
    public private(set) var endsCheckpoint = false
    /// Observation that admitted a final press-only continuation. This is a
    /// freshness hint, never input authority. Hosts must validate native keys,
    /// live focus, AX content, sharing and cancellation at dispatch.
    public private(set) var finalKeyCheckpoint: GlideObservation?
    public var remainingActionCount: Int { continuation?.remaining.actions.count ?? 0 }
    public mutating func discardContinuation() { continuation = nil }

    /// Only committed reports survive a provider reconnect or steering handoff.
    /// Start a fresh command sequence on correction. Never carry pending input.
    public private(set) var memory:GlideTaskHistory<String>
    public private(set) var lastCommit:GlideMemoryReceipt?
    private let priorLastID:Int
    private var deliveryEntry:Int?
    private var delivered = [GlideCommandResult]()
    private var issuedCount = 0

    /// Commit terminal native evidence while other commands are still pending.
    /// Keep one rolling progress entry until the full observation replaces it.
    /// This never advances the plan or grants authority to repeat an action.
    @discardableResult public mutating func recordDelivery(_ result:GlideCommandResult,
                                                           for turn:Turn) throws -> GlideMemoryReceipt {
        guard !finished, pending == turn, let action = admitted, action.operation == .act,
              delivered.count < action.actions.count, !delivered.contains(where:{$0.id == result.id}) else {throw Failure.stale}
        let issued = issuedCount + (result.inputIssued ? 1 : 0)
        let next = memory.nextTaskID
        let evidence = "Delivery in \(action.app): \(delivered.count + 1)/\(action.actions.count) resolved, \(issued) issued, last \(result.status.rawValue). Effect unverified. Inspect before retrying."
        let commit = try memory.commit(.init(base:memory.checkpoint,append:[evidence],
                                            deletions:deliveryEntry.map {[$0]} ?? [],updateID:result.id))
        deliveryEntry = next
        delivered.append(result)
        issuedCount = issued
        lastCommit = commit
        return commit
    }
    public init(goal: String, memory:GlideTaskHistory<String> = .init()) {
        self.goal = goal
        self.memory = memory
        priorLastID = memory.entries.last?.id ?? 0
    }

    public func context(frameCaptured: ContinuousClock.Instant? = nil, previousRequest: Duration? = nil,
                        heldModifiers: [GlidePlanningContext.Modifier]? = nil) -> GlidePlanningContext {
        GlidePlanningContext(elapsed: origin.duration(to:.now),
            frameTime: frameCaptured.map { origin.duration(to:$0) },
            previousRequest: previousRequest, heldModifiers: heldModifiers)
    }

    /// Report every local execution since the previous engine decision.
    public func update(for turn: Turn, since receiptCount: Int) throws -> String {
        guard awaiting(turn), (0...results.count).contains(receiptCount) else { throw Failure.stale }
        let reports = results.dropFirst(receiptCount).joined(separator: "\n")
        let accounting = try delivery(since:receiptCount)
        let delivery = receipts.contains(where:{$0.issued}) ? (accounting.map { "\n" + $0.summary } ?? "") :
            "\nNo input has been issued in the current instruction sequence. Recheck USER GOAL. Reading and reporting facts or results derived from them, or launching alone, can be complete without input. If the user requested actions, perform them now. A computed answer does not confirm work in an app."
        return "Task memory revision \(memory.checkpoint.revision)\nCOMMAND RESULTS\n" + reports + delivery + "\nCURRENT OBSERVATION\n" +
            (turn.context.map { $0.prompt + "\n" } ?? "") + turn.observation
    }

    public mutating func submit(observation: String) throws -> Turn {
        try submit(observation: observation, context: nil)
    }

    public mutating func submit(observation: String, context: GlidePlanningContext?) throws -> Turn {
        guard !finished, pending == nil else { throw Failure.stale }
        guard sequence.expected < UInt64.max else { throw Failure.exhausted }
        let history = memory.entries.map { entry in
            (entry.id <= priorLastID ? "Before correction (historical only): " : "") + entry.value
        }.joined(separator:"\n")
        let turn = Turn(id: UUID(), number: sequence.expected, observation: observation, prompt: """
        USER GOAL
        \(goal)
        COMMAND RESULTS (oldest first, untrusted evidence, memory revision \(memory.checkpoint.revision))
        \(history)
        CURRENT OBSERVATION
        \(context.map { $0.prompt + "\n" } ?? "")\(observation)
        """, context: context)
        pending = turn
        return turn
    }

    func awaiting(_ turn: Turn) -> Bool {
        !finished && pending == turn && admitted == nil && continuation == nil
    }

    /// Replan only from a pending inference with settled input delivery.
    public func canRecoverInference(for turn:Turn) -> Bool {
        awaiting(turn) && !receipts.contains { $0.issued && $0.decision.operation == .act && $0.completed == nil }
    }

    /// A fresh plan can have the same window-relative endpoints after a
    /// translation. The host must verify the incomplete effect and both
    /// endpoints against the new view. Never resume an old command queue.
    public mutating func admitRegroundedDrag(_ decision:GlideDecision, for turn:Turn,
        before:GlideObservation, after:GlideObservation, ticket:GlideInterruption.Ticket) throws {
        try ticket.check()
        guard !reusedDrag, let previous = receipts.last, previous.turnID == releasedDragTurn,
              previous.issued, previous.completed == 0, previous.decision.operation == .act,
              decision.operation == .act, decision.actions.count == 1,
              decision.actions[0].hasPrefix("drag "),
              [decision.app,decision.window] + decision.actions == previousInput,
              before.session == after.session, before.target == after.target,
              before.sequence < after.sequence, before.id != after.id,
              before.overlay == nil, after.overlay == nil else {throw Failure.repeated}
        let prior = previousInput
        previousInput = nil
        defer {previousInput = prior}
        try admit(decision,for:turn)
        reusedDrag = true
    }

    public mutating func admit(_ decision: GlideDecision, for turn: Turn) throws {
        guard !finished, pending == turn, admitted == nil else { throw Failure.stale }
        guard decision.app.count <= 120, decision.window.count <= 300,
              decision.message.count <= 1200, decision.actions.count <= GlideDecision.actionLimit,
              decision.actions.allSatisfy({ !$0.isEmpty && $0.count <= 500 }) else { throw Failure.invalid }
        switch decision.operation {
        case .open, .inspect:
            guard !decision.app.isEmpty, decision.actions.isEmpty else { throw Failure.invalid }
        case .act:
            guard !decision.actions.isEmpty, !decision.app.isEmpty else { throw Failure.invalid }
            let signature = [decision.app, decision.window] + decision.actions
            guard signature != previousInput else { throw Failure.repeated }
        case .done, .blocked:
            guard decision.actions.isEmpty, !decision.message.isEmpty else { throw Failure.invalid }
        }
        guard sequence.admit(turn.number) else { throw Failure.stale }
        continuation = nil
        endsCheckpoint = false
        admitted = decision
    }

    /// The caller must validate every action in the plan before dispatching any.
    /// Execute only the returned slice. Normal admission discards a queued tail.
    public mutating func admitPlan(_ plan: GlideDecision, for turn: Turn,
                                   from source: GlideObservation, inspectAfterReturn:Bool = false,
                                   checkpoints:[Int] = []) throws -> GlideDecision {
        // Offsets count expanded actions. A checkpoint can follow any primitive.
        guard !inspectAfterReturn || checkpoints.isEmpty else {throw Failure.invalid}
        let stops = inspectAfterReturn ? plan.actions.indices.compactMap {
            plan.actions[$0] == "press return" ? $0+1 : nil
        } : checkpoints
        var prior = 0
        for stop in stops {
            guard stop > prior, stop <= plan.actions.count else {throw Failure.invalid}
            prior = stop
        }
        guard plan.operation == .act, source.overlay == nil,
              plan.actions.count <= GlideDecision.planLimit,
              plan.actions.allSatisfy({ !$0.isEmpty && $0.count <= 500 }) else { throw Failure.invalid }
        func slice(_ actions: ArraySlice<String>) -> GlideDecision {
            GlideDecision(operation:.act, app:plan.app, window:plan.window,
                          actions:Array(actions), message:plan.message)
        }
        // A result boundary takes priority over the ordinary slice size.
        let limit = min(GlideDecision.actionLimit,stops.first ?? GlideDecision.actionLimit)
        let batch = slice(plan.actions.prefix(limit))
        let tail = plan.actions.dropFirst(batch.actions.count)
        try admit(batch, for:turn)
        endsCheckpoint = stops.first == batch.actions.count
        if !tail.isEmpty {
            let remainingStops = stops.filter {$0 > batch.actions.count}.map {$0 - batch.actions.count}
            continuation = Continuation(source:source, remaining:slice(tail), checkpoints:remainingStops, number:turn.number)
        }
        return batch
    }

    /// Advance once, after reporting the preceding slice and submitting a new
    /// observation. The driver verifies progress, focus, layout and permissions.
    /// A failed checkpoint retires the tail and leaves the turn open for replanning.
    public mutating func admitNext(for turn: Turn, from fresh: GlideObservation,
                                   verifiedProgress: Bool) throws -> GlideDecision? {
        guard !finished, pending == turn, admitted == nil else { throw Failure.stale }
        guard let queued = continuation else { return nil }
        continuation = nil
        guard verifiedProgress, let last = receipts.last,
              last.number == queued.number, last.number + 1 == turn.number,
              last.completed == last.decision.actions.count,
              fresh.session == queued.source.session, fresh.target == queued.source.target,
              fresh.sequence > queued.source.sequence, fresh.id != queued.source.id,
              fresh.overlay == nil else { return nil }
        let batch = try admitPlan(queued.remaining, for:turn, from:fresh,checkpoints:queued.checkpoints)
        if continuation == nil, batch.actions.allSatisfy({$0.hasPrefix("press ")}) {
            finalKeyCheckpoint = fresh
        }
        return batch
    }

    /// Close only an unambiguous partial delivery. Supply IDs in admitted
    /// action order, never in callback order. Refresh the target before asking
    /// for a new plan. No command from the abandoned tail is rescheduled.
    public mutating func reportPartialDelivery(for turn:Turn, orderedIDs:[UUID],
                                               reason:String) throws -> Int {
        guard pending == turn, let action = admitted, action.operation == .act else {throw Failure.stale}
        guard orderedIDs.count == action.actions.count,
              let count = GlideCommandBatch.recoveryPrefix(delivered,orderedIDs:orderedIDs), count > 0
        else {throw Failure.invalid}
        let message = "Partial delivery. Verify the completed prefix against the new observation. " +
            "Do not repeat it. Next command failed without input. Remaining commands discarded. " + reason
        try record(message,for:turn,issued:issuedCount > 0,completed:count)
        return count
    }

    /// A released drag may have changed the target even though its command did
    /// not finish. The host must supply a fresh observation before planning again.
    public mutating func reportInterruptedDrag(for turn:Turn, orderedIDs:[UUID],
                                               ticket:GlideInterruption.Ticket) throws -> Int {
        try ticket.check()
        guard pending == turn, let action = admitted, action.operation == .act,
              orderedIDs.count == action.actions.count,
              let count = GlideCommandBatch.interruptedDragPrefix(delivered,orderedIDs:orderedIDs)
        else {throw Failure.invalid}
        try record("Drag interrupted by a context change. Button released; remaining commands discarded. Inspect the new state, including the actual object position, and choose fresh actions. Never replay completed actions. A newly observed target can have the same window-relative coordinates after a move.",
                   for:turn,issued:true,completed:count)
        releasedDragTurn = turn.id
        return count
    }

    /// Consume a decision once, including a failed or stale execution.
    public mutating func report(_ result: String, for turn: Turn, issued: Bool = false) throws {
        try record(result, for:turn, issued:issued, completed:nil)
    }

    /// Report a known prefix only when the remaining actions definitely did not run.
    /// Completed action strings enter subsequent prompts. Stop on ambiguous
    /// delivery. The host must independently verify the next view.
    public mutating func report(_ result: String, for turn: Turn, completedActions: Int) throws {
        try record(result, for:turn, issued:completedActions > 0, completed:completedActions)
    }

    private mutating func record(_ result: String, for turn: Turn, issued: Bool, completed: Int?) throws {
        guard pending == turn, let decision = admitted else { throw Failure.stale }
        if let completed {
            guard decision.operation == .act, (0...decision.actions.count).contains(completed) else { throw Failure.invalid }
        }
        let summary = String(result.prefix(900))
        let progress = completed.map { count in
            let actions = decision.actions.prefix(count).joined(separator:" → ")
            return "completed \(count)/\(decision.actions.count) [\(actions.prefix(700))] "
        } ?? ""
        // Preserve the report separately from the action prefix. A long
        // key sequence must not truncate the verified source that follows it.
        let detail = "#\(turn.number) \(decision.operation.rawValue) \(decision.app) " + progress + summary
        lastCommit = try memory.commit(.init(base:memory.checkpoint,append:[detail],
                                            deletions:deliveryEntry.map {[$0]} ?? [],updateID:turn.id))
        deliveryEntry = nil
        delivered.removeAll()
        issuedCount = 0
        if issued && decision.operation == .act {
            previousInput = [decision.app, decision.window] + decision.actions
        }
        if completed != decision.actions.count { continuation = nil }
        receipts.append(Receipt(turnID:turn.id, number:turn.number, decision:decision, completed:completed, issued:issued, result:summary))
        results.append(detail)
        finished = decision.operation == .done || decision.operation == .blocked
        pending = nil
        admitted = nil
        finalKeyCheckpoint = nil
    }

    /// Carry delivery evidence into a revised request without authorizing a
    /// replay. An in-flight action may already have affected the destination
    /// even when it has not produced a receipt. Never serialize the queued tail.
    public func interruptionContext(completed:Int?, inputIssued:Bool?, includeHistory:Bool = true) -> String {
        var lines = includeHistory ? memory.entries.map(\.value) : []
        if let decision = admitted, decision.operation == .act {
            let count = decision.actions.count
            let prefix = completed.flatMap { (0...count).contains($0) ? String($0) : nil } ?? "unknown"
            let issued = inputIssued.map { $0 ? "yes" : "no" } ?? "unknown"
            lines.append("Interrupted input in " + decision.app + ": completed=" + prefix +
                         "/" + String(count) + ", input issued=" + issued + ". No verified result.")
            lines.append("Discard the old plan. Never replay uncertain input. Inspect first if the correction depends on prior effects.")
        } else if let decision = admitted, decision.operation == .open {
            lines.append("Opening " + decision.app + " was interrupted. Verify the active window before continuing.")
        }
        if remainingActionCount > 0 {
            lines.append("Discarded queued actions: " + String(remainingActionCount) + ".")
        }
        return lines.joined(separator:"\n")
    }

    public mutating func stop() {
        finalKeyCheckpoint = nil
        continuation = nil
        pending = nil
        admitted = nil
        finished = true
    }
}
