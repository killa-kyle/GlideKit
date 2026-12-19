import Foundation
import CoreMedia
import CoreGraphics

/// One provider connection across multiple steering revisions. Consume inputs
/// in one task while decoding provider updates in another. The host authorizes
/// each complete command in dispatch and uses ticket.post for native events.
@MainActor public final class GlideInferenceChannel<Observation:Sendable, Command:Sendable> {
    public typealias Stream = GlideEngineStream<Observation,Command>
    public typealias Generation = GlideGeneration<[Command]>
    public enum Failure:Error { case closed, staleRevision, invalidPacket, changedFrame }
    public enum Input:Sendable {
        case observation(UUID, Stream.FrameID, Observation, GlideDeliveryTimeline.Frame)
        /// Revision, active command ID and pixels. No dispatchable frame ID.
        case preview(UUID, UUID, GlideExecutionPreview)
        case audio(UUID, ContinuousClock.Instant, Data)
        case speechStarted(UUID, ContinuousClock.Instant)
        case instruction(UUID, ContinuousClock.Instant, String)
        case speechCommitted(UUID, ContinuousClock.Instant, String?)
        case delivery(UUID, GlideExecutionRuntime.Event)
        /// Revision, parent decision and individual native action event.
        case nativeDelivery(UUID, UUID, GlideExecutionRuntime.Event)
        case inspection(UUID, UUID, GlideDeliveryTimeline.Inspection)
        case memory(UUID, GlideMemoryReceipt)
        case retired(UUID)
    }

    /// Audio is in the format negotiated with the provider. Observations may
    /// include pixels, AX state, or both. The producer controls visual cadence.
    private let events:AsyncStream<Input>
    /// One consumer. Suppress superseded media even when it was buffered
    /// before a correction. Never suppress receipts from retired input.
    public var inputs:AsyncFilterSequence<AsyncStream<Input>> {
        events.filter { [weak self] event in
            switch event {
            case .delivery, .nativeDelivery, .inspection, .memory, .retired: return true
            case .audio(let id,_,_), .instruction(let id,_,_), .speechStarted(let id,_),
                 .speechCommitted(let id,_,_):
                return await self?.accepts(id) == true
            case .preview(let id,let command,_):
                return await self?.acceptsPreview(id,command) == true
            case .observation(let id,let frame,_,_):
                return await self?.accepts(id,frame) == true
            }
        }
    }
    // Keep terminal receipts attached to the dispatch that issued the input,
    // even when a steering revision supersedes it during native cleanup.
    func recordNative(_ event:GlideExecutionRuntime.Event, parent:UUID, revision id:UUID) {
        guard active[id]?.dispatching == parent else {return}
        output.yield(.nativeDelivery(id,parent,event))
    }

    private func accepts(_ id:UUID) -> Bool { !closed && revision == id && !current.closed }
    private func acceptsPreview(_ id:UUID,_ command:UUID) -> Bool {
        accepts(id) && current.authorized && current.dispatching == command && !awaitingSpeech
    }
    // Release any provider waiting for a frame filtered out after a driver failure.
    var onDiscard:((Stream.FrameID)->Void)?
    func accepts(_ id:UUID,_ frame:Stream.FrameID) -> Bool {
        guard accepts(id) && current.accepts(frame) else {onDiscard?(frame);return false}
        return true
    }
    /// Provider-owned notes are isolated from command authority and from
    /// audio. Return the receipt to the sender on its own control lane.
    public private(set) var memory = GlideTaskHistory<String>()
    public func commitMemory(_ update:GlideTaskHistory<String>.Update,
                             revision id:UUID) throws -> GlideMemoryReceipt {
        try check(id)
        let receipt = try memory.commit(update)
        output.yield(.memory(id,receipt))
        timeline.committed(receipt)
        return receipt
    }

    private var inspectionEpoch = UUID()
    private var awaitingSpeech = false
    private var earliestFrame:ContinuousClock.Instant?
    public private(set) var revision = UUID()
    private let output:AsyncStream<Input>.Continuation
    private let timeline:GlideDeliveryTimeline
    private let runtime:GlideExecutionRuntime
    private let dispatch:Stream.Dispatch
    private var current:Stream!
    private var active = [UUID:Stream]()
    private var pending = [UUID:(Stream.FrameID,Generation)]()
    private var terminal = Set<UUID>()
    private struct Read:Hashable {let revision:UUID; let id:UUID}
    private var reads = [Read:[CheckedContinuation<Void,Never>]]()
    private var stopped = Set<UUID>()
    private var sequence:UInt64 = 0
    private var closed = false

    public init(runtime:GlideExecutionRuntime, timeline:GlideDeliveryTimeline? = nil, dispatch:@escaping Stream.Dispatch) {
        (events,output) = AsyncStream.makeStream(of:Input.self)
        self.timeline = timeline ?? GlideDeliveryTimeline()
        self.runtime = runtime
        self.dispatch = dispatch
        connect()
        output.onTermination = { [weak self] reason in
            if case .cancelled = reason {Task { @MainActor in self?.stop() }}
        }
    }

    private func connect(ticket:GlideInterruption.Ticket? = nil) {
        let id = revision
        current = Stream(runtime:runtime,ticket:ticket ?? runtime.streamTicket(),timeline:timeline,send:{ [weak self,output] event in
            switch event {
            case .observation(let frame):
                output.yield(.observation(id,frame.id,frame.observation,frame.timing))
            case .command(let event): output.yield(.delivery(id,event))
            case .stopped:
                self?.stopped.insert(id)
                self?.retireIfDrained(id)
            }
        },dispatch:dispatch)
        current.invalidateFrames = { [weak self] in
            guard let self, self.revision == id else {return}
            self.inspectionEpoch = UUID()
            self.terminal.formUnion(self.pending.keys)
            self.pending.removeAll()
        }
        active[id] = current
    }

    private func retireIfDrained(_ id:UUID) {
        guard stopped.contains(id), !reads.keys.contains(where:{$0.revision == id}) else {return}
        stopped.remove(id)
        active[id] = nil
        output.yield(.retired(id))
        if closed && active.isEmpty {output.finish()}
    }

    @discardableResult public func observe(_ value:Observation, captured:ContinuousClock.Instant,
                                          revision id:UUID) throws -> Stream.FrameID {
        try check(id)
        guard earliestFrame.map({captured >= $0}) ?? true else {throw Failure.changedFrame}
        return try current.publish(value,captured:captured)
    }

    public func admission(of frame:Stream.FrameID) -> GlideExecutionState.Admission {
        guard !closed, !awaitingSpeech else {return .stale}
        return current.admission(of:frame)
    }

    /// Forward approved pixels while a command is active. Drop previews
    /// that are no longer actionable by the time the consumer catches up.
    @discardableResult public func preview(_ image:CGImage,presented:CMTime,after boundary:CMTime,
                                           revision id:UUID) throws -> GlideExecutionPreview? {
        try check(id)
        guard !awaitingSpeech, current.authorized, let command = current.dispatching,
              let started = current.dispatchStart, presented.isNumeric, presented > started,
              let sample = timeline.preview(image,presented:presented,after:boundary,dispatchStart:started),
              acceptsPreview(id,command) else {return nil}
        output.yield(.preview(id,command,sample))
        return sample
    }

    /// Cancel a ready plan without inventing a new user instruction. A stale
    /// receipt cannot stop later work. Drain the old dispatch before accepting
    /// a replacement frame and preserve the original connection and memory.
    public func cancelExecution(containing command:UUID,revision id:UUID) async throws -> UUID {
        try check(id)
        guard let prior = current, !awaitingSpeech, let next = prior.cancelPlan(containing:command) else {throw Failure.invalidPacket}
        await prior.flush()
        guard !closed, revision == id else {throw Failure.staleRevision}
        try next.check()
        try rotate(ticket:next)
        return revision
    }

    /// Run in a child task so decoding and input can continue during capture.
    /// Return detail to the caller without replacing a newer planning frame.
    public func inspect<T:Sendable>(id:UUID,revision generation:UUID,target:String? = nil,timeout:Duration = .seconds(3),
                                    _ read:@escaping @MainActor () async throws -> T) async throws -> T {
        try check(generation)
        guard !awaitingSpeech, pending[id] == nil, terminal.insert(id).inserted else {throw Failure.invalidPacket}
        let epoch = inspectionEpoch
        let key = Read(revision:generation,id:id)
        reads[key] = []
        defer {
            let waiters = reads.removeValue(forKey:key) ?? []
            retireIfDrained(generation)
            for waiter in waiters {waiter.resume()}
        }
        let result = try await runtime.inspect(id:id,timeline:timeline,target:target,timeout:timeout,onState:{ [output] state in
            output.yield(.inspection(generation,id,state))
        },validate:{ [self] in
            try check(generation)
            guard epoch == inspectionEpoch else {throw CancellationError()}
        },read)
        try check(generation)
        return result
    }

    public func audio(_ bytes:Data, captured:ContinuousClock.Instant, revision id:UUID) throws {
        try check(id)
        guard !bytes.isEmpty, captured <= .now else {throw Failure.invalidPacket}
        output.yield(.audio(id,captured,bytes))
    }

    /// Immediately retire any prior input authority. Keep the provider's
    /// context and timeline, including results still arriving after barge-in.
    private func rotate(ticket:GlideInterruption.Ticket? = nil) throws {
        guard !closed else {throw Failure.closed}
        current.interrupt()
        earliestFrame = .now
        revision = UUID()
        pending.removeAll()
        terminal.removeAll()
        sequence = 0
        connect(ticket:ticket)
    }

    @discardableResult public func steer(_ instruction:String) throws -> UUID {
        try rotate()
        awaitingSpeech = false
        output.yield(.instruction(revision,.now,instruction))
        return revision
    }

    /// Call from the onset callback after the real-time audio barrier has
    /// invalidated native tickets. Continue capturing before transcription.
    @discardableResult public func beginSpeech() throws -> UUID {
        try rotate()
        awaitingSpeech = true
        output.yield(.speechStarted(revision,.now))
        return revision
    }

    /// A noise-only onset never resumes stale actions. A native audio model
    /// may commit an utterance without a transcript.
    public func commitSpeech(_ transcript:String?, revision id:UUID) throws {
        try check(id)
        guard awaitingSpeech else {throw Failure.invalidPacket}
        awaitingSpeech = false
        output.yield(.speechCommitted(id,.now,transcript))
    }

    private func check(_ id:UUID) throws {
        guard !closed else {throw Failure.closed}
        guard revision == id else {throw Failure.staleRevision}
        guard !current.closed else {throw Failure.closed}
    }

    /// Batch numbers start at zero per packet. A provider may interleave
    /// independent packets. Only ready admits work, in ready arrival order.
    /// The returned IDs correlate accepted actions to individual receipts.
    @discardableResult public func receive(_ batch:Generation.Batch, for frame:Stream.FrameID,
                                          revision id:UUID) throws -> [UUID] {
        try check(id)
        guard !awaitingSpeech else {throw Failure.invalidPacket}
        guard current.accepts(frame) else {throw Failure.changedFrame}
        guard let key = batch.updates.first?.id, !terminal.contains(key) else {throw Failure.invalidPacket}
        let (original, prior) = pending[key] ?? (frame, Generation(id:key))
        guard original == frame else {throw Failure.changedFrame}
        var next = prior
        let commands = try next.receive(batch)
        if next.phase == .receiving {
            pending[key] = (frame,next)
            return []
        }
        pending[key] = nil
        terminal.insert(key)
        guard let commands else {return []}
        let ids = try current.enqueue(commands,sequence:sequence,frame:frame)
        sequence += 1
        return ids
    }

    public func stop() {
        guard !closed else {return}
        closed = true
        pending.removeAll()
        terminal.removeAll()
        current.interrupt()
        if active.isEmpty {output.finish()}
    }

    public func flush() async {
        let streams = Array(active.values)
        let inspections = Array(reads.keys)
        for stream in streams {await stream.flush()}
        for key in inspections where reads[key] != nil {
            await withCheckedContinuation {reads[key,default:[]].append($0)}
        }
    }
}
