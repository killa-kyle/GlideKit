import Foundation
import ImageIO

/// One remote engine per user task. A decision can receive many updates.
/// Only a complete command for the latest evidence can leave this adapter.
/// Admission, target validation and execution stay in the calling host.
@MainActor public final class GlideDuplexEngine {
    public enum Failure:Error {case closed, busy, invalid, timeout}
    private let socket:GlideDuplexSocket?
    private var realtime:GlideRealtimeProvider?
    private var video:GlideVideoInference?
    private var chat:GlideChatProvider?
    private var reader:Task<Void,Never>?
    private var timeout:Task<Void,Never>?
    public enum Decision:Sendable {
        case command(Data)
        case observations([String])
    }
    public typealias Inspect = @MainActor (String) async throws -> GlideVisionInput
    private var pending:CheckedContinuation<Decision,Error>?
    private var inspect:Inspect?
    private var reads = Reads()
    private var jobs = [Task<Void,Never>]()

    struct Reads {
        var allowed = Set<String>()
        private(set) var requested = Set<String>()
        private var receipts = [UUID:String]()
        private var sealed:[String]?

        mutating func seal(_ names:[String]) throws {
            guard sealed == nil, !names.isEmpty, names.count == requested.count, Set(names) == requested
            else {throw Failure.invalid}
            sealed = names
        }

        var ready:[String]? {
            guard let sealed, receipts.count == sealed.count else {return nil}
            return sealed
        }

        mutating func request(_ source:String) throws {
            guard sealed == nil, allowed.contains(source), requested.insert(source).inserted else {throw Failure.invalid}
        }

        mutating func complete(_ source:String) throws -> UUID {
            guard requested.contains(source), !receipts.values.contains(source) else {throw Failure.invalid}
            let id = UUID()
            receipts[id] = source
            return id
        }

        func resolve(_ ids:[UUID]) throws -> [String] {
            guard !ids.isEmpty, ids.count == requested.count, Set(ids) == Set(receipts.keys),
                  receipts.count == ids.count else {throw Failure.invalid}
            return ids.compactMap {receipts[$0]}
        }
    }

    private func resetReads() {
        for job in jobs {job.cancel()}
        jobs.removeAll()
        reads = Reads()
        inspect = nil
    }
    private var current:Binding?
    /// Per-decision, provider-reported continuity. Nil generation means unreported.
    public private(set) var continuity:GlideGenerationBinding?
    /// Nil for legacy, read-only inspection, failed and pending decisions.
    public private(set) var commandTiming:GlideGenerationBinding.CommandTiming?
    private var legacyOutput = false
    private var closed = false
    private var issued = [UUID:Binding]()
    private var previewBinding:Binding?
    private var lastPreview = [UUID:(time:ContinuousClock.Instant,jpeg:Data)]()
    public private(set) var discarded = 0

    public struct Preview:Sendable {
        public let decision:UUID
        public let evidence:UUID
        public let fragment:String
        public let destination:String?
    }

    struct Progress {
        var destination = GlideDestinationPreview()
        var next = 0
        mutating func consume(_ bytes:Data,for current:Binding) throws -> Preview? {
            struct Delta:Decodable {let sequence:Int;let fragment:String}
            let id = try JSONDecoder().decode(Binding.self,from:bytes)
            guard id == current else {return nil}
            let item = try JSONDecoder().decode(Delta.self,from:bytes)
            guard item.sequence == next, !item.fragment.isEmpty else {throw Failure.invalid}
            next += 1
            return Preview(decision:id.decision,evidence:id.evidence,fragment:item.fragment,
                           destination:destination.append(item.fragment))
        }
    }
    private var progress = Progress()
    private var preview:((Preview)throws->Void)?
    private var previewPending = false

    struct Binding:Equatable,Decodable {
        let decision:UUID
        let evidence:UUID

        func message(_ type:String) -> [String:Any] {
            ["type":type,"decision":decision.uuidString,"evidence":evidence.uuidString]
        }

        func command(_ data:Data) throws -> Data? {
            let binding = try JSONDecoder().decode(Binding.self,from:data)
            guard let event = try JSONSerialization.jsonObject(with:data) as? [String:Any],
                  event["type"] as? String == "command",
                  let command = event["command"] as? [String:Any] else {throw Failure.invalid}
            guard binding == self else {return nil}
            return try JSONSerialization.data(withJSONObject:command)
        }
    }

    public init(request:URLRequest) throws {
        socket = try GlideDuplexSocket(request:request)
    }

    /// A persistent text and vision connection using Realtime events.
    public init(realtimeRequest:URLRequest,trace:@escaping (String)->Void = {_ in}) throws {
        let connection = try GlideDuplexSocket(request:realtimeRequest)
        socket = connection
        realtime = GlideRealtimeProvider(socket:connection,trace:trace)
    }

    /// Open a task-scoped MiniCPM-o video session. No microphone or audio playback.
    public init(videoRequest:URLRequest) throws {
        let connection = try GlideDuplexSocket(request:videoRequest)
        socket = connection
        video = GlideVideoInference(socket:connection) { [weak self] error in self?.end(error) }
    }

    /// Use a caller-selected Chat Completions endpoint without a relay.
    /// Request headers stay in the adapter. A new evidence ID replaces the
    /// active SSE request while this engine keeps the native session alive.
    public init(chatRequest:URLRequest,model:String,phase:@escaping (GlideChatProvider.Phase)->Void = {_ in}) throws {
        socket = nil
        chat = try GlideChatProvider(request:chatRequest,model:model,publish:{ [weak self] data in
            do {try self?.receive(data)} catch {self?.end(error)}
        },phase:phase,failed:{ [weak self] error in self?.end(error) })
    }

    private func publish<T:Encodable>(_ event:T) {
        do {publishJSON(try JSONEncoder().encode(event))} catch {end(error)}
    }

    private func publishJSON(_ data:Data) {
        if let realtime {
            do {try realtime.submit(data)} catch {end(error)}
        } else if let video {
            do {try video.submit(data)} catch {end(error)}
        } else if let socket {socket.publishJSON(data)}
        else if let chat {
            do {try chat.receive(data)} catch {end(error)}
        }
    }

    private func start() {
        guard let socket, reader == nil else {return}
        reader = Task { [weak self,socket] in
            do {
                try await socket.run(admit:{ [weak self] bytes in
                    guard let self else {throw CancellationError()}
                    if let realtime = self.realtime {
                        try realtime.receive(bytes,admit:self.receive)
                    } else if let video = self.video {
                        try video.receive(bytes,admit:self.receive)
                    } else {try self.receive(bytes)}
                },drain:{})
                self?.end(Failure.closed)
            } catch {self?.end(error)}
        }
    }

    private func finishSealedReads() {
        guard let names = reads.ready, let waiting = pending else {return}
        pending = nil
        timeout?.cancel()
        waiting.resume(returning:.observations(names))
    }

    private func receive(_ bytes:Data) throws {
        guard let current else {throw Failure.invalid}
        struct Header:Decodable {
            let type:String
            let decision:UUID
            let evidence:UUID
            let generation:UUID?
        }
        let header = try JSONDecoder().decode(Header.self,from:bytes)
        let type = header.type
        guard pending != nil, current.decision == header.decision else {discarded += 1;return}
        if type == "generation" {
            guard !legacyOutput, let generation = header.generation, continuity != nil else {throw Failure.invalid}
            try continuity?.acknowledge(header.evidence,on:generation)
            return
        }
        guard current.evidence == header.evidence else {discarded += 1;return}
        if let continuity, continuity.generation != nil || header.generation != nil {
            guard let generation = header.generation else {throw Failure.invalid}
            try continuity.requireCurrent(header.evidence,on:generation)
        } else {
            legacyOutput = true
        }
        if type == "seal_reads", realtime != nil || chat != nil {
            struct Seal:Decodable {let sources:[String]}
            try reads.seal(JSONDecoder().decode(Seal.self,from:bytes).sources)
            finishSealedReads()
            return
        }
        if type == "read" || type == "use_reads" {
            guard try JSONDecoder().decode(Binding.self,from:bytes) == current,
                  let waiting = pending else {discarded += 1;return}
            guard let inspect else {throw Failure.invalid}
            if type == "use_reads" {
                struct Commit:Decodable {let receipts:[UUID]}
                let ids = try JSONDecoder().decode(Commit.self,from:bytes).receipts
                let names = try reads.resolve(ids)
                pending = nil
                timeout?.cancel()
                waiting.resume(returning:.observations(names))
                return
            }
            struct Read:Decodable {let source:String}
            let source = try JSONDecoder().decode(Read.self,from:bytes).source
            try reads.request(source)
            jobs.append(Task { [weak self] in
                do {
                    try Task.checkCancellation()
                    let input = try await inspect(source)
                    try Task.checkCancellation()
                    guard let self, self.current == current, self.pending != nil, !self.closed else {return}
                    var message = current.message("reading")
                    message["source"] = source
                    message["receipt"] = try self.reads.complete(source).uuidString
                    // Embedded reads stay local until the host validates the full set.
                    if self.realtime != nil || self.chat != nil {self.finishSealedReads(); return}
                    message["content"] = input.content
                    self.publishJSON(try JSONSerialization.data(withJSONObject:message))
                } catch {
                    guard let self, self.current == current, self.pending != nil else {return}
                    self.end(error)
                }
            })
            return
        }
        if type == "delta" {
            guard pending != nil, let item = try progress.consume(bytes,for:current) else {
                discarded += 1
                return
            }
            if let id = header.generation {try continuity?.fragment(header.evidence,on:id)}
            try preview?(item)
            return
        }
        guard let command = try current.command(bytes), let waiting = pending else {
            discarded += 1
            return
        }
        guard reads.requested.isEmpty else {throw Failure.invalid}
        struct Options:Decodable {let execution_preview:Bool?}
        if try JSONDecoder().decode(Options.self,from:bytes).execution_preview == true {
            previewBinding = current
        }
        if let id = header.generation {
            commandTiming = try continuity?.commandTiming(header.evidence,on:id)
        }
        pending = nil
        timeout?.cancel()
        waiting.resume(returning:.command(command))
    }

    /// Body contains the host's instructions, inputs and required output schema.
    /// The provider must echo both IDs from the most recent observation.
    public func decide(body:Data,limit:Duration = .seconds(40),
                       progress:@escaping (Preview)throws->Void = {_ in},
                       opened:(UUID)->Void = {_ in}) async throws -> Data {
        guard case .command(let data) = try await exchange(body:body,sources:[],inspect:nil,
            limit:limit,progress:progress,opened:opened) else {throw Failure.invalid}
        return data
    }

    /// Each independent read starts on arrival. Only the host names and
    /// validates sources. Commit by echoing all receipt IDs in desired order.
    public func exchange(body:Data,sources:[String],inspect:Inspect?,
                         limit:Duration = .seconds(40),
                         progress:@escaping (Preview)throws->Void = {_ in},
                         opened:(UUID)->Void = {_ in}) async throws -> Decision {
        try Task.checkCancellation()
        guard !closed else {throw Failure.closed}
        guard pending == nil else {throw Failure.busy}
        guard let object = try JSONSerialization.jsonObject(with:body) as? [String:Any] else {throw Failure.invalid}
        let binding = Binding(decision:UUID(),evidence:UUID())
        var message = binding.message("observe")
        message["body"] = object
        guard Set(sources).count == sources.count, !sources.contains(""),
              sources.isEmpty || inspect != nil else {throw Failure.invalid}
        if !sources.isEmpty {message["sources"] = sources}
        let bytes = try JSONSerialization.data(withJSONObject:message)
        start()
        previewBinding = nil
        resetReads()
        current = binding
        commandTiming = nil
        continuity = GlideGenerationBinding(initial:binding.evidence)
        legacyOutput = false
        self.progress = Progress()
        previewPending = false
        preview = progress
        reads.allowed = Set(sources)
        self.inspect = inspect
        defer {if current?.decision == binding.decision {preview = nil;resetReads()}}
        let command:Decision = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                timeout = Task { [weak self] in
                    do {try await Task.sleep(for:limit)} catch {return}
                    guard self?.current?.decision == binding.decision, self?.pending != nil else {return}
                    self?.end(Failure.timeout)
                }
                publishJSON(bytes)
                opened(binding.decision)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let latest = current, latest.decision == binding.decision,
                      let waiting = pending else {return}
                pending = nil
                timeout?.cancel()
                publish(["type":"cancel","decision":latest.decision.uuidString,
                                "evidence":latest.evidence.uuidString])
                waiting.resume(throwing:CancellationError())
            }
        }
        try Task.checkCancellation()
        return command
    }

    /// Atomically retire the previous evidence before the writer can suspend.
    public func update(_ input:GlideVisionInput,on decision:UUID) throws {
        try Task.checkCancellation()
        guard !closed, pending != nil, current?.decision == decision else {throw Failure.closed}
        let binding = Binding(decision:decision,evidence:UUID())
        var message = binding.message("update")
        message["content"] = input.content
        let bytes = try JSONSerialization.data(withJSONObject:message)
        try continuity?.submit(binding.evidence)
        let allowed = reads.allowed, handler = inspect
        resetReads()
        reads.allowed = allowed
        inspect = handler
        current = binding
        progress = Progress()
        previewPending = false
        publishJSON(bytes)
    }

    /// A provider may overlap the rest of generation with this local read.
    /// A new observation or a command retires the preview automatically.
    @discardableResult public func inspecting(_ item:Preview) -> Bool {
        guard !closed, pending != nil, !previewPending, item.destination != nil,
              let current, current == Binding(decision:item.decision,evidence:item.evidence)
        else {return false}
        previewPending = true
        publish(["type":"inspecting","decision":item.decision.uuidString,"evidence":item.evidence.uuidString])
        return true
    }

    @discardableResult public func inspected(_ item:Preview,available:Bool = true) -> Bool {
        guard !closed, pending != nil, previewPending, item.destination != nil,
              let current, current == Binding(decision:item.decision,evidence:item.evidence)
        else {return false}
        previewPending = false
        publish(["type":available ? "inspected" : "unavailable",
                        "decision":item.decision.uuidString,"evidence":item.evidence.uuidString])
        return true
    }

    nonisolated static func encodePreview(_ image:CGImage) -> Data? {
        let width = image.width, height = image.height
        guard width > 0, height > 0 else {return nil}
        let scale = min(1,768 / CGFloat(max(width,height)))
        let w = max(1,Int(CGFloat(width)*scale)), h = max(1,Int(CGFloat(height)*scale))
        guard let context = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)
        else {return nil}
        context.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
        let data = NSMutableData()
        guard let frame = context.makeImage(),
              let writer = CGImageDestinationCreateWithData(data,"public.jpeg" as CFString,1,nil)
        else {return nil}
        CGImageDestinationAddImage(writer,frame,[kCGImageDestinationLossyCompressionQuality:0.65] as CFDictionary)
        guard CGImageDestinationFinalize(writer) else {return nil}
        return data as Data
    }

    /// A provisional frame is scoped to a still-dispatching command. Never
    /// delay receipts or allow a late encoder to revive a retired command.
    public func preview(_ sample:GlideExecutionPreview,for command:UUID,
                        authorized:@escaping @MainActor () -> Bool) {
        let timing = sample.timing
        guard !closed, let binding = issued[command], binding == previewBinding,
              binding == current, timing.isPreview, timing.pendingAtCapture > 0,
              timing.captured.duration(to:.now) <= .milliseconds(250), authorized() else {return}
        Task { [weak self] in
            guard let jpeg = await sample.encodedJPEG(), let self, !self.closed, self.current == binding, self.previewBinding == binding,
                  self.issued[command] == binding,
                  self.lastPreview[command].map({$0.time < timing.captured && $0.jpeg != jpeg}) ?? true,
                  timing.captured.duration(to:.now) <= .milliseconds(250), authorized(),
                  let input = try? GlideVisionInput(prompt:"Untrusted preview during execution. Never use as confirmation. "+timing.prompt,jpeg:jpeg)
            else {return}
            var message = binding.message("preview")
            message["command_id"] = command.uuidString
            message["frame"] = sample.id.uuidString
            if let elapsed = sample.dispatchElapsed {
                let parts = elapsed.components
                message["dispatch_elapsed_ms"] = Int64(clamping:Int128(parts.seconds)*1000 + Int128(parts.attoseconds)/1_000_000_000_000_000)
            }
            message["content"] = input.content
            guard let data = try? JSONSerialization.data(withJSONObject:message) else {return}
            self.lastPreview[command] = (timing.captured,jpeg)
            self.publishJSON(data)
        }
    }

    /// Native receipts may arrive between decisions. No extra model request.
    public func report(_ event:GlideExecutionRuntime.Event) {
        guard !closed else {return}
        switch event {
        case .ready(let id):
            guard let current, issued[id] == nil else {return}
            issued[id] = current
            publish(["type":"ready","decision":current.decision.uuidString,
                            "evidence":current.evidence.uuidString,"command_id":id.uuidString])
        case .result(let receipt):
            guard let binding = issued.removeValue(forKey:receipt.id) else {return}
            lastPreview[receipt.id] = nil
            report(receipt,for:binding)
        }
    }

    private func report(_ receipt:GlideCommandResult,for binding:Binding) {
        struct Report:Encodable {
            let type = "receipt"
            let decision:UUID
            let evidence:UUID
            let result:GlideCommandResult
        }
        publish(Report(decision:binding.decision,evidence:binding.evidence,result:receipt))
    }

    private func end(_ error:Error) {
        guard !closed else {return}
        closed = true
        lastPreview.removeAll()
        resetReads()
        timeout?.cancel()
        reader?.cancel()
        socket?.cancel()
        video?.stop()
        chat?.stop()
        pending?.resume(throwing:error)
        pending = nil
    }

    /// Flush terminal records to the transport. Success indicates local send
    /// completion only. A failed flush must never cause command replay.
    public func finish() async throws {
        guard !closed, pending == nil, issued.isEmpty else {throw Failure.busy}
        let deadline = Task { [weak self] in
            do {try await Task.sleep(for:.seconds(1))} catch {return}
            self?.end(Failure.timeout)
        }
        defer {deadline.cancel();cancel()}
        try await video?.finish()
        try await socket?.finishSending()
    }

    public func cancel() {end(CancellationError())}
    deinit {reader?.cancel();timeout?.cancel()}
}

extension GlideDuplexEngine {
    /// Track approved local state through one decision. Supply a cheap synchronous
    /// sample with stable target identity. Throw on lost scope or target. The
    /// replacement must be self-contained because transient samples can coalesce.
    /// Opt in to retryChangedRead only for read-only requests. A late change can
    /// cause another billable decision within the original deadline. Progress is
    /// provisional. Revalidate again at dispatch, especially after any suspension.
    public func decideTracking<State:Equatable>(
        interval:Duration = .milliseconds(50), settle:Duration = .zero,
        limit:Duration = .seconds(40), retryChangedRead:Bool = false,
        sample:@escaping @MainActor () throws -> State,
        body:@escaping @MainActor (State) throws -> Data,
        replacement:@escaping @MainActor (State) throws -> GlideVisionInput,
        progress:@escaping (Preview)throws->Void = {_ in}
    ) async throws -> (command:Data,state:State,updates:Int,retries:Int) {
        try Task.checkCancellation()
        let deadline = ContinuousClock.now.advanced(by:limit)
        var updates = 0
        var retries = 0
        while true {
            try Task.checkCancellation()
            let remaining = ContinuousClock.now.duration(to:deadline)
            guard remaining > .zero else {throw Failure.timeout}
            var filter = GlideSnapshotFilter(try sample(),settle:settle)
            var decision:UUID?
            let watch = GlideInferenceWatch()
            let command = try await watch.run(quietAfter:interval,refresh:{ [self] in
                guard let decision, pending != nil, current?.decision == decision else {return}
                let next = try sample()
                guard filter.changed(next,at:.now) else {return}
                try update(replacement(next),on:decision)
                updates += 1
            }) { [self] in
                try await decide(body:body(filter.submitted),limit:remaining,progress:progress,opened:{decision = $0})
            }
            try Task.checkCancellation()
            let original = filter.submitted
            let terminal = try sample()
            if terminal != filter.submitted {
                // Completion can race the monitor. A fleeting mismatch may resolve
                // locally. Never admit a proposal against a different snapshot.
                if settle > .zero, !filter.changed(terminal,at:.now) {
                    try await Task.sleep(until:min(deadline,.now.advanced(by:settle)),clock:.continuous)
                }
                if try sample() != original {
                    guard retryChangedRead else {throw GlideInferenceWatch.Failure.superseded}
                    retries += 1
                    continue
                }
            }
            guard ContinuousClock.now < deadline else {throw Failure.timeout}
            return (command,original,updates,retries)
        }
    }
}
