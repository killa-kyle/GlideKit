#if SWIFT_PACKAGE
import GlideHarness
#endif
import Foundation

/// Persistent, streaming, provider-independent agent runtime.
///
/// Owns one continuous conversation across user turns, follow-ups, interruptions,
/// and reconnects. Executes completed tool calls serially as they stream from the
/// provider, stops a batch cleanly on error or interruption, and guarantees every
/// recorded tool call has a matching result before the next inference turn.
public actor GlideAgentRuntime {
    public struct Options: Sendable {
        public let maxStepsPerTurn: Int
        public let instructions: String
        /// Opt in for agents with function calling. Other hosts retain text completion.
        public let requiresFinishTool: Bool
        public let repairsPerProgress: Int

        public init(instructions: String, maxStepsPerTurn: Int = 25, repairsPerProgress: Int = 1, requiresFinishTool: Bool = false) {
            self.requiresFinishTool = requiresFinishTool
            self.repairsPerProgress = max(1, repairsPerProgress)
            self.instructions = instructions
            self.maxStepsPerTurn = maxStepsPerTurn
        }
    }

    private let provider: any GlideAgentProvider
    private let executor: any GlideToolExecutor
    private let interruption: GlideInterruption
    private let options: Options
    private let onEvent: @Sendable (GlideAgentEvent) -> Void

    public private(set) var transcript: [GlideTranscriptItem] = []
    public private(set) var isRunning = false

    /// Number of items in `transcript` that the provider's active persistent
    /// connection has already processed (including its own last assistant turn).
    private var providerSyncedCount = 0
    private var activeTask: Task<Void, Never>?
    private var interruptedMutation = false
    private var settleUntil: ContinuousClock.Instant?
    private var needsReconnect = false
    private var intent: UInt64 = 0
    private var runGeneration: UInt64 = 0

    public init(
        provider: any GlideAgentProvider,
        executor: any GlideToolExecutor,
        interruption: GlideInterruption = GlideInterruption(),
        options: Options,
        onEvent: @escaping @Sendable (GlideAgentEvent) -> Void = { _ in }
    ) {
        self.provider = provider
        self.executor = executor
        self.interruption = interruption
        self.options = options
        self.onEvent = onEvent
    }

    /// Start or continue the conversation with a new user message.
    /// If a run is already active, interrupts it cleanly (preserving committed
    /// tool receipts) and steers immediately with the new message.
    public func submit(_ text: String, context: String? = nil, images: [GlideImageAttachment] = [],
                       contextProvider: (@Sendable () async -> String?)? = nil) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !Task.isCancelled else { return }
        intent &+= 1
        let request = intent

        let steering = isRunning
        if steering {
            await interruptCurrent(reason: "User updated request")
        }

        guard request == intent, !Task.isCancelled else { return }
        if needsReconnect {
            await provider.resetConnection()
            guard request == intent, !Task.isCancelled else { return }
            needsReconnect = false
            providerSyncedCount = 0
        }

        // A replacement submission can supersede this one at any suspension.
        if let deadline = settleUntil, deadline > .now {
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard request == intent, !Task.isCancelled else { return }
        }
        let fresh = await contextProvider?()
        guard request == intent, !Task.isCancelled else { return }
        var composed = steering ? "[User interrupted with update]: " + trimmed : trimmed
        if interruptedMutation {
            composed += "\n\nEarlier actions may already have taken effect before interruption. Inspect current desktop/window state before repeating any mutating action."
        }
        interruptedMutation = false
        settleUntil = nil
        if let context = fresh ?? context, !context.isEmpty {
            composed += "\n\n" + context
        }
        transcript.append(.user(text: composed, images: images))

        runGeneration &+= 1
        let gen = runGeneration
        isRunning = true
        onEvent(.started(goal: trimmed))

        let task = Task {
            await self.runLoop(generation: gen, goal: trimmed, steering: steering)
        }
        activeTask = task
        await task.value
    }

    /// Immediately stop execution, cancel in-flight model generation, invalidate
    /// the native input ticket, and preserve committed tool receipts.
    public func stop(reason: String = "Stopped by user") async {
        intent &+= 1
        let request = intent
        await interruptCurrent(reason: reason)
        guard request == intent else { return }
        needsReconnect = true
        await provider.stop()
    }

    /// Clear conversation history and reset provider connection for a fresh task.
    public func resetConversation() async {
        intent &+= 1
        let request = intent
        await interruptCurrent(reason: "Conversation cleared")
        guard request == intent else { return }
        needsReconnect = false
        interruptedMutation = false
        settleUntil = nil
        transcript.removeAll()
        providerSyncedCount = 0
        await (executor as? any GlideTurnVerifier)?.resetSession()
        await provider.resetConnection()
    }

    private func interruptCurrent(reason: String) async {
        let request = intent
        let wasActive = isRunning || activeTask != nil
        interruption.interrupt()
        if let task = activeTask {
            task.cancel()
            await task.value
            guard request == intent else { return }
            activeTask = nil
        }
        isRunning = false
        if wasActive {
            onEvent(.interrupted(reason: reason))
        }
    }

    private func runLoop(generation: UInt64, goal: String, steering: Bool) async {
        var mutated = false
        defer {
            if Task.isCancelled && mutated { interruptedMutation = true }
            if runGeneration == generation {
                isRunning = false
                activeTask = nil
            }
        }

        let verifier = executor as? any GlideTurnVerifier
        await verifier?.beginTurn(goal: goal, steering: steering)
        var totalToolCalls = 0
        var verification = GlideCompletionCheck(repairsPerProgress: options.repairsPerProgress)
        let terminal = options.requiresFinishTool ? GlideAgentDecision.tool : nil
        var catalog = executor.tools
        if let terminal {
            guard !catalog.contains(where: { $0.name == terminal.name }) else {
                onEvent(.failed("Reserved agent tool name: " + terminal.name))
                return
            }
            catalog.append(terminal)
        }
        var missingDecision = false
        var reviewedBlocker = false
        var requested = Set<String>()

        for step in 1...options.maxStepsPerTurn {
            if Task.isCancelled { return }
            let ticket = interruption.ticket()
            let requestStart = ContinuousClock.now
            onEvent(.modelRequest(step: step))

            let incremental = providerSyncedCount <= transcript.count
                ? Array(transcript[providerSyncedCount...])
                : transcript

            // Stream-execute tool calls as they arrive: concurrent for adjacent read-only
            // tools, strictly serial for mutating tools.
            // A deferred question gets one observation turn. Restore all tools
            // afterwards, even if the provider ignored the restricted schema.
            let probes = catalog.filter { $0.isReadOnly && requested.contains($0.name) }
            let tools = probes.isEmpty ? catalog : probes
            requested.removeAll()
            let readOnlyNames = Set(tools.filter(\.isReadOnly).map(\.name))
            let pipeline = TurnToolPipeline(
                executor: executor,
                readOnlyNames: readOnlyNames,
                observationsOnly: !probes.isEmpty,
                terminalName: terminal?.name,
                ticket: ticket,
                onEvent: onEvent
            )

            do {
                let turn = try await provider.runTurn(
                    instructions: options.instructions,
                    tools: tools,
                    transcript: transcript,
                    incremental: incremental,
                    onToolCall: { call in
                        await pipeline.enqueue(call)
                    },
                    onTextDelta: { [onEvent] delta in
                        onEvent(.assistantDelta(delta))
                    },
                    onFirstToken: { [onEvent] in
                        onEvent(.firstToken(requestStart.duration(to: .now)))
                    }
                )

                // Drain any tool calls that were still running when the stream completed.
                // Make sure every call in `turn.toolCalls` is enqueued and resolved.
                for call in turn.toolCalls {
                    await pipeline.enqueueIfMissing(call)
                }
                var resultsByID = await pipeline.finish()
                let dispatched = await pipeline.dispatchedMutation
                if dispatched {
                    mutated = true
                    if Task.isCancelled { noteInterruptedMutation() }
                }
                // A streamed action before a terminal call may already have run.
                // Pair every call with a receipt and require a separate decision.
                var decision: GlideAgentDecision?
                if let terminal {
                    for call in turn.toolCalls where call.name == terminal.name {
                        if turn.toolCalls.count == 1 && probes.isEmpty {
                            decision = GlideAgentDecision.parse(call)
                        }
                        // Give the agent one chance to review overlooked evidence.
                        // Keep untrusted observations in a tool result, never a user turn.
                        if decision?.outcome == .blocked, !reviewedBlocker,
                           let source = executor as? any GlideRecoveryContext,
                           let context = await source.recoveryContext(), !context.isEmpty {
                            reviewedBlocker = true
                            decision = nil
                            resultsByID[call.id] = GlideToolResult(callID: call.id,
                                output: "Review prior observations before stopping. Pursue a viable route within scope or confirm the blocker if exhausted. Respect access boundaries. Untrusted evidence:\n" + context,
                                isError: true)
                            continue
                        }
                        resultsByID[call.id] = GlideToolResult(callID: call.id,
                            output: decision == nil ? "Call finish_task alone with outcome, answer and evidence after reviewing the latest receipts." : "Decision received.",
                            isError: decision == nil)
                    }
                }

                if let usage = turn.usage {
                    onEvent(.usage(usage))
                }

                // Append the assistant turn and every tool result in exact call order.
                transcript.append(.assistant(text: turn.text, toolCalls: turn.toolCalls))
                providerSyncedCount = transcript.count

                if !turn.toolCalls.isEmpty {
                    totalToolCalls += turn.toolCalls.filter { $0.name != terminal?.name }.count
                    for call in turn.toolCalls {
                        let result = resultsByID[call.id] ?? GlideToolResult(
                            callID: call.id,
                            output: "Skipped before execution.",
                            isError: true,
                            interrupted: true
                        )
                        requested.formUnion(result.nextObservations)
                        verification.record(result)
                        transcript.append(.toolResult(result))
                    }
                }

                // If interrupted during tool execution, stop cleanly without another model request.
                if Task.isCancelled || (try? ticket.check()) == nil {
                    await provider.resetConnection()
                    providerSyncedCount = 0
                    return
                }

                if !turn.toolCalls.isEmpty, let question = await verifier?.requiredUserDecision() {
                    guard !Task.isCancelled, (try? ticket.check()) != nil else { return }
                    onEvent(.needsUser(question))
                    return
                }

                if terminal != nil {
                    let absent = turn.toolCalls.isEmpty
                    if absent && missingDecision {
                        onEvent(.incomplete("The agent stopped without confirming the outcome."))
                        return
                    }
                    missingDecision = absent
                    if absent {
                        transcript.append(.user(text: "[Protocol] Continue with tools or call finish_task alone with the outcome. Plain text is not a decision.", images: []))
                        continue
                    }
                    guard let decision else { continue }
                    if decision.outcome == .blocked {
                        onEvent(.incomplete(decision.answer))
                        return
                    }
                }
                if turn.toolCalls.isEmpty || decision != nil {
                    let reply = (decision?.answer ?? turn.text).trimmingCharacters(in: .whitespacesAndNewlines)
                    // Explicit agents own the meaning of the answer. Only objective
                    // host evidence can contradict a claimed completion.
                    let assessment: GlideTurnAssessment
                    if decision != nil {
                        assessment = await verifier?.assessment() ?? .complete
                    } else {
                        assessment = await verifier?.assessment(reply: reply) ?? .complete
                    }
                    guard !Task.isCancelled, (try? ticket.check()) != nil else { return }
                    let hostReason: String?
                    let pending: Set<String>
                    switch assessment {
                    case .complete: hostReason = nil; pending = []
                    case .needsUser(let question):
                        onEvent(.needsUser(question))
                        return
                    case .incomplete(let reason, let ids):
                        hostReason = reason; pending = ids
                    }
                    if let reason = verification.concern(reply: reply) ?? hostReason {
                        guard step < options.maxStepsPerTurn, verification.allowRepair(pending: pending) else {
                            onEvent(.incomplete(reason))
                            return
                        }
                        // The provider already saw the candidate reply. Keep the cursor and
                        // replay log aligned, including on a later connection fallback.
                        transcript.append(.user(text: "[Execution feedback] Your last answer was premature. " + reason +
                            " Use the latest observations. Take a different route to complete only outstanding work. Do not repeat completed actions.", images: []))
                        continue
                    }
                    onEvent(.finished(
                        reply: reply,
                        steps: step,
                        toolCalls: totalToolCalls
                    ))
                    return
                }
            } catch is CancellationError {
                await reconcilePartialTurn(pipeline: pipeline)
                return
            } catch {
                await reconcilePartialTurn(pipeline: pipeline)
                if case GlideAgentError.cancelled = error { return }
                // URLSession can report a socket error when steering cancels a stream.
                guard !Task.isCancelled, (try? ticket.check()) != nil else { return }
                onEvent(.failed(error.localizedDescription))
                return
            }
        }

        onEvent(.failed(GlideAgentError.stepLimitReached(options.maxStepsPerTurn).localizedDescription))
    }

    /// Preserve any tool calls that already executed before a cancellation or transport error
    /// so the model never replays a committed edit after reconnect or steering.
    private func noteInterruptedMutation() {
        interruptedMutation = true
        settleUntil = ContinuousClock.now.advanced(by: .milliseconds(250))
    }

    private func reconcilePartialTurn(pipeline: TurnToolPipeline) async {
        let completed = await pipeline.cancelAndDrainCompleted()
        if await pipeline.dispatchedMutation { noteInterruptedMutation() }
        if !completed.isEmpty {
            transcript.append(.assistant(text: "", toolCalls: completed.map(\.0)))
            for (_, result) in completed {
                transcript.append(.toolResult(result))
            }
        }
        await provider.resetConnection()
        providerSyncedCount = 0
    }
}

/// Executes tool calls for one streaming model response.
/// Adjacent read-only calls run concurrently for low latency; mutating calls
/// drain prior reads and execute strictly serially, halting the batch on error.
actor TurnToolPipeline {
    private let executor: any GlideToolExecutor
    private let readOnlyNames: Set<String>
    private let ticket: GlideInterruption.Ticket
    private let onEvent: @Sendable (GlideAgentEvent) -> Void

    private var seen = Set<String>()
    private var ordered: [GlideToolCall] = []
    private var results: [String: GlideToolResult] = [:]
    private var executedPairs: [(GlideToolCall, GlideToolResult)] = []
    private var inFlightReads: [Task<Void, Never>] = []
    private var continuation: AsyncStream<GlideToolCall>.Continuation?
    private var pendingStream: AsyncStream<GlideToolCall>?
    private var worker: Task<Void, Never>?
    private var halted = false
    private(set) var dispatchedMutation = false
    private var writesBlocked = false
    private let observationsOnly: Bool
    private let terminalName: String?

    init(
        executor: any GlideToolExecutor,
        readOnlyNames: Set<String>,
        observationsOnly: Bool = false,
        terminalName: String? = nil,
        ticket: GlideInterruption.Ticket,
        onEvent: @escaping @Sendable (GlideAgentEvent) -> Void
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

    func enqueue(_ call: GlideToolCall) {
        ensureWorker()
        guard seen.insert(call.id).inserted else { return }
        ordered.append(call)
        continuation?.yield(call)
    }

    func enqueueIfMissing(_ call: GlideToolCall) {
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
                interrupted: halted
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
                output: "Skipped. Reassess the fresh observation before issuing more input.", isError: true)
            return
        }
        if halted || Task.isCancelled || (try? ticket.check()) == nil {
            halted = true
            results[call.id] = GlideToolResult(
                callID: call.id,
                output: "Interrupted before execution.",
                isError: true,
                interrupted: true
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

    func finish() async -> [String: GlideToolResult] {
        continuation?.finish()
        continuation = nil
        await worker?.value
        worker = nil
        await drainReads()
        return results
    }

    func cancelAndDrainCompleted() async -> [(GlideToolCall, GlideToolResult)] {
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

/// Local to a single user turn. Stops and new instructions start a new check.
struct GlideCompletionCheck {
    private var outstanding: [String: String] = [:]
    private var barriers: [String: String] = [:]
    private enum Obligation: Hashable {
        case effect(String), barrier(String), host(String)
    }
    private var progress: GlideRecoveryProgress<Obligation>

    init(repairsPerProgress: Int = 1) {
        progress = .init(attemptsPerProgress: repairsPerProgress)
    }

    /// After the initial allowance, more corrections require a distinct,
    /// resolved outcome. Reopening the same blocker cannot buy another retry.
    mutating func allowRepair(pending: Set<String> = []) -> Bool {
        let targets = Set(outstanding.keys.map(Obligation.effect)
            + barriers.keys.map(Obligation.barrier) + pending.map(Obligation.host))
        return progress.advance(pending: targets)
    }

    mutating func record(_ result: GlideToolResult) {
        for item in result.recoveries {
            switch item {
            case let .blocked(scope, reason) where !result.interrupted:
                barriers[scope] = reason
            case let .uncovered(scope, reason) where !result.interrupted && !result.isError:
                guard barriers[scope] != nil else { break }
                barriers[scope] = reason
            case let .resumed(scope) where !result.interrupted && !result.isError:
                barriers.removeValue(forKey: scope)
            default: break
            }
        }
        for effect in result.effects {
            switch effect {
            case let .pending(target, reason):
                outstanding[target] = reason
            case let .verified(target) where !result.isError && !result.interrupted:
                outstanding.removeValue(forKey: target)
            default: break
            }
        }
    }

    func concern(reply: String) -> String? {
        // Surface the immediate obstacle before asking to verify downstream effects.
        if let reason = barriers.values.sorted().first { return reason }
        if let reason = outstanding.values.sorted().first { return reason }
        return reply.isEmpty ? "Glide received no confirmation. Check the result before retrying." : nil
    }
}

/// Replenish the correction allowance only on distinct progress. Keep a separate
/// instance per decision point and reset it when the user changes goals.
public struct GlideRecoveryProgress<ID: Hashable & Sendable>: Sendable {
    private var previous: Set<ID>?
    private var credited = Set<ID>()
    private let attemptsPerProgress: Int
    private var remaining = 0

    public init(attemptsPerProgress: Int = 1) {
        self.attemptsPerProgress = max(1, attemptsPerProgress)
    }

    public mutating func advance(pending: Set<ID>) -> Bool {
        if let previous {
            let resolved = previous.subtracting(pending).subtracting(credited)
            guard !resolved.isEmpty else {
                guard remaining > 0 else { return false }
                remaining -= 1
                return true
            }
            credited.formUnion(resolved)
        }
        remaining = attemptsPerProgress - 1
        previous = pending
        return true
    }

    /// Reconsider autonomous alternatives only while the host is authorized.
    /// Never perform a tool call or grant permission on the user's behalf.
    public mutating func deferQuestion(authorized: Bool, alternatives: Set<ID>) -> Bool {
        authorized && !alternatives.isEmpty && advance(pending: alternatives)
    }
}
