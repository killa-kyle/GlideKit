#if SWIFT_PACKAGE
@_spi(Execution) import GlideHarness
#endif
import Foundation
import CoreMedia

/// Task-local causality. A receipt before capture does not prove the UI has repainted.
@MainActor public final class GlideDeliveryTimeline {
    public struct Frame: Sendable, Equatable {
        public let captured: ContinuousClock.Instant
        public let issuedBeforeCapture: Int
        public let issuedSinceCapture: Int
        /// Outstanding commands when this frame was published.
        public let pending: Int
        public let pendingAtCapture: Int
        /// Preview frames are evidence of work in progress, never an inspection.
        public let isPreview: Bool
        public var prompt:String {
            "input_receipts_before_frame=\(issuedBeforeCapture) after_frame=\(issuedSinceCapture) pending=\(pending) pending_at_capture=\(pendingAtCapture). Delivery may precede repaint. Never replay uncertain input."
        }
    }

    private var pending = Set<UUID>()
    private var readyTimes = [ContinuousClock.Instant]()
    private var terminalTimes = [ContinuousClock.Instant]()
    private var issued = [ContinuousClock.Instant]()
    public enum Inspection: String,Sendable {
        case started, succeeded
        case pending = "inspection_pending"
        case timeout = "inspection_timeout"
        case retired = "turn_ended"
        case failed = "execution_failed"
        public var status:String? {
            switch self {
            case .started: return nil
            case .succeeded: return "succeeded"
            case .pending: return "skipped"
            case .timeout, .retired, .failed: return "failed"
            }
        }
    }
    /// Transport-neutral event order across steering, independent of model turns.
    /// Supply a lightweight sink (for example an AsyncStream continuation).
    public struct Feedback:Sendable {
        public enum Payload:Sendable {
            case delivery(GlideExecutionRuntime.Event)
            case observation(UUID,Frame)
            case memory(GlideMemoryReceipt)
            case inspection(UUID,Inspection)
        }
        public let sequence:UInt64
        public let emitted:ContinuousClock.Instant
        public let pending:Int
        public let issued:Int
        public let payload:Payload
    }
    private let send:@MainActor (Feedback) -> Void
    private var sequence:UInt64 = 0
    public init(send:@escaping @MainActor (Feedback)->Void = {_ in}) { self.send = send }
    private func emit(_ payload:Feedback.Payload) {
        sequence += 1
        send(.init(sequence:sequence,emitted:.now,pending:pending.count,issued:issued.count,payload:payload))
    }
    func inspection(_ id:UUID,_ state:Inspection) {emit(.inspection(id,state))}
    public func committed(_ receipt:GlideMemoryReceipt) {emit(.memory(receipt))}
    @discardableResult public func observed(id:UUID,at captured:ContinuousClock.Instant) -> Frame {
        let timing = frame(at:captured)
        emit(.observation(id,timing))
        return timing
    }
    public func record(_ event:GlideExecutionRuntime.Event) {
        switch event {
        case .ready(let id):
            if pending.insert(id).inserted {readyTimes.append(.now)}
        case .result(let receipt):
            if pending.remove(receipt.id) != nil {
                let time = ContinuousClock.now
                terminalTimes.append(time)
                if receipt.inputIssued {issued.append(time)}
            }
        }
        emit(.delivery(event))
    }

    public func frame(at captured:ContinuousClock.Instant) -> Frame {
        timing(at:captured,preview:false)
    }

    func timing(at captured:ContinuousClock.Instant,preview:Bool) -> Frame {
        func count(_ events:[ContinuousClock.Instant]) -> Int {
            var low = 0, high = events.count
            while low < high {
                let mid = low + (high - low) / 2
                if events[mid] <= captured {low = mid + 1} else {high = mid}
            }
            return low
        }
        let before = count(issued)
        return Frame(captured:captured,issuedBeforeCapture:before,issuedSinceCapture:issued.count-before,
                     pending:pending.count,pendingAtCapture:count(readyTimes)-count(terminalTimes),isPreview:preview)
    }

    func recordPreview(_ id:UUID,_ timing:Frame) {recordObservation(id,timing)}
    fileprivate func recordObservation(_ id:UUID,_ timing:Frame) {
        emit(.observation(id,timing))
    }
}

/// One steering generation per stream. Observations and complete command
/// packets can arrive independently. The host owns authorization and transport.
@MainActor public final class GlideEngineStream<Observation,Command> {
    public enum Failure:Error {case closed, invalidSequence, staleFrame, empty}
    public struct FrameID:Hashable,Sendable {
        fileprivate let generation:UUID
        fileprivate let stamp:GlideExecutionState.Stamp
        public let isProvisional:Bool
        public let id:UUID
        public let captured:ContinuousClock.Instant
    }
    public struct Frame {
        public let id:FrameID
        public let observation:Observation
        public let timing:GlideDeliveryTimeline.Frame
    }
    public enum Event {
        case observation(Frame)
        case command(GlideExecutionRuntime.Event)
        case stopped
    }
    public typealias Dispatch = @MainActor (FrameID,Command,GlideCommandBatch.Attempt,GlideInterruption.Ticket) async throws -> Void
    private struct Packet {
        let batch:GlideCommandBatch
        let frame:FrameID
        let commands:[Command]
    }
    private let runtime:GlideExecutionRuntime
    private let ticket:GlideInterruption.Ticket
    private let timeline:GlideDeliveryTimeline
    private let send:@MainActor (Event)->Void
    private let dispatch:Dispatch
    private var sequence = GlideBatchSequence()
    private var generation = UUID()
    private var captureFloor:ContinuousClock.Instant?
    var invalidateFrames:(()->Void)?
    func accepts(_ frame:FrameID) -> Bool {frame.generation == generation}
    private var latest:FrameID?
    private var queue = ArraySlice<Packet>()
    private var outstanding = Set<UUID>()
    private(set) var dispatching:UUID?
    private(set) var dispatchStart:CMTime?
    var authorized:Bool {ticket.isCurrent}
    private var worker:Task<Void,Never>?
    public private(set) var closed = false

    /// Use a runtime dedicated to this connection. Interrupt cancels its active inspection and input.
    public convenience init(runtime:GlideExecutionRuntime, timeline:GlideDeliveryTimeline? = nil, send:@escaping @MainActor (Event)->Void,
                dispatch:@escaping Dispatch) {
        self.init(runtime:runtime,ticket:runtime.streamTicket(),timeline:timeline,send:send,dispatch:dispatch)
    }

    init(runtime:GlideExecutionRuntime,ticket:GlideInterruption.Ticket,timeline:GlideDeliveryTimeline?,
         send:@escaping @MainActor (Event)->Void,dispatch:@escaping Dispatch) {
        self.timeline = timeline ?? GlideDeliveryTimeline()
        self.runtime = runtime
        self.ticket = ticket
        self.send = send
        self.dispatch = dispatch
    }

    /// Recheck immediately before transmitting a prepared observation.
    /// A preview can inform steering but cannot establish completion.
    public func admission(of frame:FrameID) -> GlideExecutionState.Admission {
        guard !closed, ticket.isCurrent, accepts(frame), latest == frame else {return .stale}
        let live = runtime.state.classify(frame.stamp)
        if live == .stale {return .stale}
        return frame.isProvisional || !outstanding.isEmpty ? .provisional : live
    }

    /// Supply the acquisition instant, never the time encoding finished.
    @discardableResult public func publish(_ observation:Observation, captured:ContinuousClock.Instant) throws -> FrameID {
        guard !closed else {throw Failure.closed}
        try ticket.check()
        guard captured <= .now, captureFloor.map({captured >= $0}) ?? true,
              latest.map({captured > $0.captured}) ?? true else {throw Failure.staleFrame}
        let stamp = runtime.state.stamp(target:generation.uuidString,captured:captured)
        let admission = runtime.state.admit(stamp)
        guard admission != .stale else {throw Failure.staleFrame}
        let preview = admission == .provisional || !outstanding.isEmpty
        let id = FrameID(generation:generation,stamp:stamp,isProvisional:preview,id:UUID(),captured:captured)
        latest = id
        let timing = timeline.timing(at:captured,preview:preview)
        timeline.recordObservation(id.id,timing)
        send(.observation(.init(id:id,observation:observation,timing:timing)))
        return id
    }

    /// Accept only complete authorized commands. Never enqueue a provider delta.
    /// Dispatch must recheck the live target, including after any earlier packet.
    @discardableResult public func enqueue(_ commands:[Command], sequence number:UInt64,
                                          frame:FrameID) throws -> [UUID] {
        guard !closed else {throw Failure.closed}
        try ticket.check()
        guard frame.generation == generation else {throw Failure.staleFrame}
        guard !commands.isEmpty else {throw Failure.empty}
        guard sequence.admit(number) else {throw Failure.invalidSequence}
        let batch = GlideCommandBatch(commands:commands)
        queue.append(Packet(batch:batch,frame:frame,commands:commands))
        if worker == nil {worker = Task {await drain()}}
        for id in batch.ids {emit(.ready(id))}
        return batch.ids
    }

    private func emit(_ event:GlideExecutionRuntime.Event) {
        switch event {
        case .ready(let id): outstanding.insert(id)
        case .result(let result): outstanding.remove(result.id)
        }
        timeline.record(event)
        send(.command(event))
    }

    private func drain() async {
        defer {worker = nil}
        while let packet = queue.popFirst() {
            if queue.isEmpty {queue = []}
            else if queue.startIndex >= 64 && queue.startIndex >= queue.count {
                // Release consumed payloads even for a continuously busy host.
                queue = ArraySlice(Array(queue))
            }
            if closed || !accepts(packet.frame) {
                packet.batch.skipRemaining()
                for receipt in packet.batch.results() {emit(.result(receipt))}
                continue
            }
            do {
                try await runtime.execute([packet.batch],ticket:ticket,onEvent:{ [self] event in
                    // Publish successes immediately. On failure wait until the
                    // scheduler has sealed the skipped suffix, so a consumer
                    // reacting to the failure can already publish a new frame.
                    if case .result(let result) = event, result.status == .succeeded {emit(event)}
                }) { [self] ticket in
                    try await packet.batch.perform(packet.commands,ticket:ticket) { [self] command,attempt in
                        self.dispatching = attempt.id
                        self.dispatchStart = CMClockGetTime(CMClockGetHostTimeClock())
                        defer {self.dispatching = nil; self.dispatchStart = nil}
                        attempt.beginDispatch()
                        try await self.dispatch(packet.frame,command,attempt,ticket)
                    }
                }
            } catch {
                let receipts = packet.batch.results()
                if !closed, ticket.isCurrent, !(error is CancellationError), !Task.isCancelled,
                   packet.batch.verifiedPartial || GlideCommandBatch.recoveryPrefix(receipts,orderedIDs:packet.batch.ids) != nil {
                    // Preserve the interruption ticket and provider session.
                    // Only a new capture can authorize a replacement packet.
                    generation = UUID()
                    latest = nil
                    captureFloor = .now
                    invalidateFrames?()
                } else if !closed {
                    closed = true
                    runtime.interrupt(ifCurrent:ticket)
                }
                for receipt in receipts where receipt.status != .succeeded {emit(.result(receipt))}
            }
        }
        if closed {send(.stopped)}
    }

    /// Stop only if the named command is still outstanding. Do not mint
    /// replacement authority if a voice or manual stop won the race.
    func cancelPlan(containing command:UUID) -> GlideInterruption.Ticket? {
        guard !closed, outstanding.contains(command),
              let next = runtime.cancelPlan(ticket) else {return nil}
        closed = true
        if worker == nil {send(.stopped)}
        return next
    }

    public func flush() async {await worker?.value}
    public func interrupt() {
        guard !closed else {return}
        closed = true
        runtime.interrupt(ifCurrent:ticket)
        if worker == nil {send(.stopped)}
    }
}
