import Foundation

/// One remote engine per user task. A decision can receive many updates.
/// Only a complete command for the latest evidence can leave this adapter.
/// Admission, target validation and execution stay in the calling host.
@MainActor public final class GlideDuplexEngine {
    public enum Failure:Error {case closed, busy, invalid, timeout}
    private let socket:GlideDuplexSocket
    private var reader:Task<Void,Never>?
    private var timeout:Task<Void,Never>?
    private var pending:CheckedContinuation<Data,Error>?
    private var current:Binding?
    private var closed = false
    private var issued = [UUID:Binding]()
    public private(set) var discarded = 0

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

    private func start() {
        guard reader == nil else {return}
        reader = Task { [weak self,socket] in
            do {
                try await socket.run(admit:{ [weak self] bytes in
                    guard let self else {throw CancellationError()}
                    try self.receive(bytes)
                },drain:{})
                self?.end(Failure.closed)
            } catch {self?.end(error)}
        }
    }

    private func receive(_ bytes:Data) throws {
        guard let current else {throw Failure.invalid}
        guard let command = try current.command(bytes), let waiting = pending else {
            discarded += 1
            return
        }
        pending = nil
        timeout?.cancel()
        waiting.resume(returning:command)
    }

    /// Body contains the host's instructions, inputs and required output schema.
    /// The provider must echo both IDs from the most recent observation.
    public func decide(body:Data,limit:Duration = .seconds(40),
                       opened:(UUID)->Void = {_ in}) async throws -> Data {
        try Task.checkCancellation()
        guard !closed else {throw Failure.closed}
        guard pending == nil else {throw Failure.busy}
        guard let object = try JSONSerialization.jsonObject(with:body) as? [String:Any] else {throw Failure.invalid}
        let binding = Binding(decision:UUID(),evidence:UUID())
        var message = binding.message("observe")
        message["body"] = object
        let bytes = try JSONSerialization.data(withJSONObject:message)
        start()
        current = binding
        let command:Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                timeout = Task { [weak self] in
                    do {try await Task.sleep(for:limit)} catch {return}
                    guard self?.current?.decision == binding.decision, self?.pending != nil else {return}
                    self?.end(Failure.timeout)
                }
                socket.publishJSON(bytes)
                opened(binding.decision)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let latest = current, latest.decision == binding.decision,
                      let waiting = pending else {return}
                pending = nil
                timeout?.cancel()
                socket.publish(["type":"cancel","decision":latest.decision.uuidString,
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
        current = binding
        socket.publishJSON(bytes)
    }

    /// Native receipts may arrive between decisions. No extra model request.
    public func report(_ event:GlideExecutionRuntime.Event) {
        guard !closed else {return}
        switch event {
        case .ready(let id):
            guard let current, issued[id] == nil else {return}
            issued[id] = current
            socket.publish(["type":"ready","decision":current.decision.uuidString,
                            "evidence":current.evidence.uuidString,"command_id":id.uuidString])
        case .result(let receipt):
            guard let binding = issued.removeValue(forKey:receipt.id) else {return}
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
        socket.publish(Report(decision:binding.decision,evidence:binding.evidence,result:receipt))
    }

    private func end(_ error:Error) {
        guard !closed else {return}
        closed = true
        timeout?.cancel()
        reader?.cancel()
        socket.cancel()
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
        try await socket.finishSending()
    }

    public func cancel() {end(CancellationError())}
    deinit {reader?.cancel();timeout?.cancel()}
}
