import Foundation
import CoreMedia
import CoreGraphics

/// Connect an authorized host driver to a provider without giving the provider
/// closures or native input authority. Commands may be submitted independently.
@MainActor public final class GlideAgentSession<Observation:Sendable> {
    public typealias Channel = GlideInferenceChannel<Observation,UUID>
    public typealias Frame = Channel.Stream.FrameID
    public typealias Driver = @MainActor (GlideCommandBatch.Attempt,GlideInterruption.Ticket) async throws -> Void
    private final class Work {
        let driver:Driver
        var error:Error?
        var waiter:CheckedContinuation<GlideCommandResult,Error>?
        init(_ driver:@escaping Driver) {self.driver = driver}
    }
    private var awaiting:[Frame:CheckedContinuation<Observation,Error>] = [:]
    private var jobs:[UUID:Work] = [:]
    private var receipts:[UUID:UUID] = [:]
    private var reader:Task<Void,Never>?
    private var closed = false
    public private(set) var revision = UUID()
    private lazy var channel = Channel(runtime:GlideExecutionRuntime()) { [weak self] _,key,attempt,ticket in
        guard let work = self?.jobs[key] else {throw CancellationError()}
        do {try ticket.check();try await work.driver(attempt,ticket)}
        catch {work.error = error;throw error}
    }

    public init(instruction:String, feedback:@escaping @MainActor (Channel.Input)->Void) throws {
        revision = try channel.steer(instruction)
        channel.onDiscard = { [weak self] frame in
            self?.awaiting.removeValue(forKey:frame)?.resume(throwing:Channel.Failure.changedFrame)
        }
        let events = channel.inputs
        reader = Task { [weak self] in
            for await event in events {
                guard let self else {return}
                if case .observation(_,let frame,let sample,_) = event {
                    self.awaiting.removeValue(forKey:frame)?.resume(returning:sample)
                }
                feedback(event)
                if case .delivery(_, .result(let result)) = event,
                   let key = self.receipts.removeValue(forKey:result.id),
                   let job = self.jobs.removeValue(forKey:key) {
                    if let error = job.error {job.waiter?.resume(throwing:error)}
                    else if result.status == .succeeded {job.waiter?.resume(returning:result)}
                    else {job.waiter?.resume(throwing:CancellationError())}
                }
            }
        }
    }

    deinit {reader?.cancel()}

    @discardableResult public func observe(_ value:Observation,captured:ContinuousClock.Instant) throws -> Frame {
        try channel.observe(value,captured:captured,revision:revision)
    }

    /// Deliver the reviewed observation in order with receipts and steering.
    /// A superseded revision must never start a provider request.
    public func deliver(_ value:Observation,captured:ContinuousClock.Instant) async throws -> (Frame,Observation) {
        try Task.checkCancellation()
        let id = revision
        let frame = try observe(value,captured:captured)
        let sample:Observation = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {awaiting[frame] = $0}
        } onCancel: { [weak self] in
            Task { @MainActor in self?.awaiting.removeValue(forKey:frame)?.resume(throwing:CancellationError()) }
        }
        try Task.checkCancellation()
        guard !closed, revision == id, channel.accepts(id,frame) else {throw CancellationError()}
        return (frame,sample)
    }

    private func retireFrames() {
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
            if case .result(let receipt) = event, receipt.inputIssued {attempt.markIssued()}
            channel.recordNative(event,parent:attempt.id,revision:submitted)
        }
    }

    /// Await only this receipt. No stream-wide flush or wait for later commands.
    @discardableResult public func execute(on frame:Frame,driver:@escaping Driver) async throws -> GlideCommandResult {
        try Task.checkCancellation()
        guard !closed else {throw CancellationError()}
        let submitted = revision
        let key = UUID()
        let job = Work(driver)
        let ids = try channel.receive(.init(batch:0,updates:[
            .init(id:key,op:.begin),.init(id:key,op:.ready,command:[key])
        ]),for:frame,revision:revision)
        guard let id = ids.first else {throw Channel.Failure.invalidPacket}
        jobs[key] = job
        receipts[id] = key
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {job.waiter = $0}
        } onCancel: { [weak self] in
            Task { @MainActor in
                guard let self, self.revision == submitted, self.jobs[key] != nil else {return}
                self.stop()
            }
        }
    }
}
