import Foundation
import CoreMedia
import CoreGraphics

/// Convenience session for hosts whose actions live entirely inside the driver.
public typealias GlideAgentSession<Observation:Sendable> = GlideProviderSession<Observation,Void>

/// A single channel carries provider deltas, approved typed commands, live
/// observations, and receipts. Each generation is bound to one frame and revision.
@MainActor public final class GlideProviderSession<Observation:Sendable,Command:Sendable> {
    public typealias Channel = GlideInferenceChannel<Observation,Command>
    public typealias Frame = Channel.Stream.FrameID
    public typealias Observer = @MainActor (Generation,Frame,Observation) -> Void
    public typealias Driver = @MainActor (GlideCommandBatch.Attempt,GlideInterruption.Ticket) async throws -> Void
    public typealias Handler = @MainActor (Command,GlideCommandBatch.Attempt,GlideInterruption.Ticket) async throws -> Void

    @MainActor public final class Generation {
        public let id = UUID()
        public let frame:Frame
        public let revision:UUID
        public private(set) var nextBatch:UInt64 = 0
        public private(set) var deltaBytes = 0
        private weak var session:GlideProviderSession?

        fileprivate init(_ owner:GlideProviderSession,_ source:Frame) throws {
            session = owner
            revision = owner.revision
            frame = source
            _ = try send(.begin)
        }

        deinit {
            guard let session else {return}
            let packet = Channel.Generation.Batch(batch:nextBatch,updates:[.init(id:id,op:.cancelled)])
            Task { @MainActor [weak session,frame,revision,id] in
                session?.observers[id] = nil
                _ = try? session?.channel.receive(packet,for:frame,revision:revision)
            }
        }

        private func send(_ op:Channel.Generation.Update.Operation, text:String? = nil,
                          command:[Command]? = nil) throws -> [UUID] {
            guard let session else {throw Channel.Failure.invalidPacket}
            let ids = try session.channel.receive(.init(batch:nextBatch,updates:[
                .init(id:id,op:op,append:text,command:command)
            ]),for:frame,revision:revision)
            nextBatch += 1
            return ids
        }

        public func append(_ fragment:String) throws {
            try Task.checkCancellation()
            _ = try send(.delta,text:fragment)
            deltaBytes += fragment.utf8.count
        }

        /// Run an independent read while this generation continues to decode.
        /// The supplied closure must not issue input. Feedback contains the read
        /// ID and phase; its value stays with the caller, never a new frame.
        /// A correction, cancellation or committed generation retires late reads.
        public func inspect<Value:Sendable>(id request:UUID = UUID(),target:String? = nil,timeout:Duration = .seconds(3),
                                            _ read:@escaping @MainActor () async throws -> Value) async throws -> Value {
            try Task.checkCancellation()
            guard let owner = session, owner.channel.accepts(revision,frame) else {throw CancellationError()}
            let result = try await owner.channel.inspect(id:request,revision:revision,target:target,timeout:timeout) { [self] in
                guard session === owner else {throw CancellationError()}
                let value = try await read()
                try Task.checkCancellation()
                guard session === owner else {throw CancellationError()}
                return value
            }
            try Task.checkCancellation()
            guard session === owner, owner.channel.accepts(revision,frame) else {throw CancellationError()}
            return result
        }

        public func cancel() {
            session?.observers[id] = nil
            _ = try? send(.cancelled)
            session = nil
        }

        /// Submit only a completed, approved command. The stream worker
        /// cannot begin dispatch until this actor returns to its executor.
        public func submit(_ command:Command, driver:@escaping Handler) throws -> Submission {
            try Task.checkCancellation()
            guard let owner = session, let key = try send(.ready,command:[command]).first else {
                throw Channel.Failure.invalidPacket
            }
            owner.observers[id] = nil
            session = nil
            let submission = Submission(owner,key,revision)
            owner.jobs[key] = Work(driver,submission)
            return submission
        }
    }

    @MainActor public final class Submission {
        public let id:UUID
        private let revision:UUID
        private var owner:GlideProviderSession?
        private var result:Result<GlideCommandResult,Error>?
        private var waiters:[CheckedContinuation<GlideCommandResult,Error>] = []

        fileprivate init(_ owner:GlideProviderSession,_ id:UUID,_ revision:UUID) {
            self.owner = owner
            self.id = id
            self.revision = revision
        }

        fileprivate func finish(_ result:Result<GlideCommandResult,Error>) {
            self.result = result
            owner = nil
            for waiter in waiters {waiter.resume(with:result)}
            waiters.removeAll()
        }

        /// Wait for this command only. Cancellation of the issuing task
        /// stops the active revision, never a later correction.
        public func value() async throws -> GlideCommandResult {
            if let result {return try result.get()}
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation {waiters.append($0)}
            } onCancel: { [weak self] in
                Task { @MainActor in
                    guard let self, let owner = self.owner, owner.revision == self.revision else {return}
                    owner.stop()
                }
            }
        }
    }

    private final class Work {
        let driver:Handler
        let submission:Submission
        var error:Error?
        init(_ driver:@escaping Handler,_ submission:Submission) {
            self.driver = driver
            self.submission = submission
        }
    }
    /// Project each complete observation into stable target IDs and signatures.
    /// Include only fields that invalidate commands, such as instance, window
    /// and document identity. An omitted target is no longer available.
    public typealias Targets = @MainActor (Observation) -> [String:String]
    private let targets:Targets?
    private var bindings:[String:(signature:String,since:ContinuousClock.Instant)] = [:]

    /// Check immediately before an effect, including after any suspension.
    /// A target that vanished and returned needs a new source observation.
    public func requireTarget(_ key:String, on source:Frame) throws {
        try validateFeed(source,revision:revision)
        guard let binding = bindings[key], binding.since <= source.captured else {
            throw Channel.Failure.changedFrame
        }
    }

    // Keep only an identity, never retain a second copy of the screen.
    private var newestFrame:Frame?
    public private(set) var deliveredFrame:Frame?
    private var awaiting:[Frame:CheckedContinuation<Observation,Error>] = [:]
    private var observers:[UUID:@MainActor (Frame,Observation)->Void] = [:]
    private var jobs:[UUID:Work] = [:]
    private var reader:Task<Void,Never>?
    private var closed = false
    public private(set) var revision = UUID()
    private lazy var channel = Channel(runtime:GlideExecutionRuntime()) { [weak self] _,command,attempt,ticket in
        guard let work = self?.jobs[attempt.id] else {throw CancellationError()}
        do {try ticket.check();try await work.driver(command,attempt,ticket)}
        catch {work.error = error;throw error}
    }

    public init(instruction:String, targets:Targets? = nil, feedback:@escaping @MainActor (Channel.Input)->Void) throws {
        self.targets = targets
        revision = try channel.steer(instruction)
        channel.onDiscard = { [weak self] frame in
            self?.awaiting.removeValue(forKey:frame)?.resume(throwing:Channel.Failure.changedFrame)
        }
        let events = channel.inputs
        reader = Task { [weak self] in
            for await event in events {
                guard let self else {return}
                if case .observation(_,let frame,let sample,_) = event {
                    // The channel filter may have suspended before hopping to
                    // this actor. Only forward the newest complete snapshot.
                    guard !self.closed, self.newestFrame == frame,
                          self.channel.accepts(self.revision,frame) else {
                        self.awaiting.removeValue(forKey:frame)?.resume(throwing:Channel.Failure.changedFrame)
                        continue
                    }
                    self.deliveredFrame = frame
                    self.awaiting.removeValue(forKey:frame)?.resume(returning:sample)
                }
                feedback(event)
                if case .delivery(_, .result(let result)) = event,
                   let job = self.jobs.removeValue(forKey:result.id) {
                    if let error = job.error {job.submission.finish(.failure(error))}
                    else if result.status == .succeeded {job.submission.finish(.success(result))}
                    else {job.submission.finish(.failure(CancellationError()))}
                }
            }
        }
    }

    deinit {reader?.cancel()}

    @discardableResult public func observe(_ value:Observation,captured:ContinuousClock.Instant) throws -> Frame {
        let current = revision
        let frame = try channel.observe(value,captured:captured,revision:current)
        newestFrame = frame
        deliveredFrame = nil
        // No older delivery can start a new decision. Existing commands
        // retain their independent per-target admission checks.
        for waiter in awaiting.values {waiter.resume(throwing:Channel.Failure.changedFrame)}
        awaiting.removeAll()
        if let targets {
            let signatures = targets(value)
            var next:[String:(signature:String,since:ContinuousClock.Instant)] = [:]
            for (key,signature) in signatures {
                if let prior = bindings[key], prior.signature == signature {next[key] = prior}
                else {next[key] = (signature,captured)}
            }
            bindings = next
        }
        // Evaluate against the complete new binding set, including removals.
        for (id,work) in planners {
            if let keys = work.reading, keys.allSatisfy({ key in bindings[key].map { $0.since <= work.frame.captured } == true }) {continue}
            planners.removeValue(forKey:id)?.cancel()
        }
        // Snapshot the IDs. A callback can cancel, submit or start a replacement.
        // Never replay this observation to the replacement it just created.
        for key in observers.keys {
            guard !closed, current == revision, newestFrame == frame else {break}
            observers[key]?(frame,value)
        }
        guard !closed, current == revision else {throw CancellationError()}
        return frame
    }

    /// Deliver the reviewed observation in order with receipts and steering.
    /// A superseded revision must never start a provider request.
    public func deliver(_ value:Observation,captured:ContinuousClock.Instant) async throws -> (Frame,Observation) {
        try Task.checkCancellation()
        let id = revision
        let frame = try observe(value,captured:captured)
        // A synchronous observer can itself publish a replacement.
        guard newestFrame == frame else {throw Channel.Failure.changedFrame}
        let sample:Observation = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {awaiting[frame] = $0}
        } onCancel: { [weak self] in
            Task { @MainActor in self?.awaiting.removeValue(forKey:frame)?.resume(throwing:CancellationError()) }
        }
        try Task.checkCancellation()
        guard !closed, revision == id, channel.accepts(id,frame) else {throw CancellationError()}
        try requireDelivered(frame)
        return (frame,sample)
    }

    /// Distinguish steering evidence from a fresh post-action observation.
    /// Host validation of the actual effect is still required.
    public func admission(of frame:Frame) -> GlideExecutionState.Admission {
        guard !closed, deliveredFrame == frame else {return .stale}
        return channel.admission(of:frame)
    }

    /// Check again after preparation awaits and immediately before starting
    /// inference. A queued replacement is sufficient to retire this snapshot.
    public func requireDelivered(_ frame:Frame) throws {
        try validateFeed(frame,revision:revision)
        guard newestFrame == frame, deliveredFrame == frame else {throw Channel.Failure.changedFrame}
    }

    private struct Planner {
        let frame:Frame
        let reading:Set<String>?
        let cancel:() -> Void
    }
    private var planners = [UUID:Planner]()

    /// A read-only conclusion may outlive incidental changes to unrelated
    /// targets. Each dependency must have held continuously since capture.
    /// This check never authorizes an effect or a new provider request.
    public func requireEvidence(_ frame:Frame,reading keys:Set<String>?) throws {
        guard let keys else {return try requireDelivered(frame)}
        guard !keys.isEmpty else {throw Channel.Failure.changedFrame}
        for key in keys {try requireTarget(key,on:frame)}
    }

    private func cancelPlanners() {
        let current = planners
        planners.removeAll()
        for work in current.values {work.cancel()}
    }

    /// For providers that cannot incorporate new observations mid-generation.
    /// By default each new observation cancels the previous request. For a
    /// pure conclusion only, pass the complete nonempty set of target keys
    /// covering its evidence. Missing or changed targets cancel immediately.
    /// The closure must only produce a proposal. Recheck the frame at dispatch.
    public func infer<Value:Sendable>(on frame:Frame,reading keys:Set<String>? = nil,
        _ generate:@escaping @MainActor () async throws -> Value) async throws -> Value {
        try requireDelivered(frame)
        if let keys {try requireEvidence(frame,reading:keys)}
        let id = UUID()
        let expected = revision
        let task = Task { @MainActor in
            try Task.checkCancellation()
            try self.requireDelivered(frame)
            return try await generate()
        }
        planners[id] = Planner(frame:frame,reading:keys,cancel:{task.cancel()})
        defer {planners[id] = nil}
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {task.cancel()}
        try Task.checkCancellation()
        guard !closed, revision == expected else {throw CancellationError()}
        try requireEvidence(frame,reading:keys)
        return try result.get()
    }

    private func retireFrames() {
        cancelPlanners()
        newestFrame = nil
        deliveredFrame = nil
        bindings.removeAll()
        observers.removeAll()
        for waiter in awaiting.values {waiter.resume(throwing:CancellationError())}
        awaiting.removeAll()
    }

    /// A preview can inform the provider, but cannot authorize another command.
    @discardableResult public func preview(_ image:CGImage,presented:CMTime,after boundary:CMTime) throws -> GlideExecutionPreview? {
        try channel.preview(image,presented:presented,after:boundary,revision:revision)
    }

    public func steer(_ text:String) throws {retireFrames();revision = try channel.steer(text)}
    public func beginSpeech() throws {retireFrames();revision = try channel.beginSpeech()}
    public func commitSpeech(_ text:String?) throws {try channel.commitSpeech(text,revision:revision)}
    public func stop() {closed = true;retireFrames();channel.stop()}

    /// Connect a native executor's onEvent callback inside the driver.
    /// Each action reaches the provider before the enclosing decision finishes.
    public func nativeReporter(for attempt:GlideCommandBatch.Attempt) -> @MainActor (GlideExecutionRuntime.Event)->Void {
        let submitted = revision
        return { [channel] event in
            attempt.recordNative(event)
            channel.recordNative(event,parent:attempt.id,revision:submitted)
        }
    }

    func validateFeed(_ frame:Frame,revision expected:UUID) throws {
        try Task.checkCancellation()
        guard !closed else {throw Channel.Failure.closed}
        guard revision == expected else {throw Channel.Failure.staleRevision}
        guard channel.accepts(expected,frame) else {throw Channel.Failure.changedFrame}
    }

    /// Forward fresh observations synchronously before a late completion
    /// can submit on this actor. Cancel only the affected generation, or
    /// forward the sample to a duplex provider. Keep this callback nonblocking.
    public func begin(on frame:Frame, observing:Observer? = nil) throws -> Generation {
        try Task.checkCancellation()
        guard !closed else {throw CancellationError()}
        let update = try Generation(self,frame)
        if let observing {
            observers[update.id] = { [weak update] next,sample in
                guard let update else {return}
                observing(update,next,sample)
            }
        }
        return update
    }
}

extension GlideProviderSession where Command == Void {
    @discardableResult public func execute(on frame:Frame,driver:@escaping Driver) async throws -> GlideCommandResult {
        let update = try begin(on:frame)
        let submission = try update.submit(()) { _,attempt,ticket in try await driver(attempt,ticket) }
        return try await submission.value()
    }
}
