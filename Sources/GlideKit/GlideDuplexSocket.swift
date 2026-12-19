import Foundation

/// One task-scoped connection. Feedback can arrive before the handshake,
/// during command decoding and while admitted work drains. Never reconnect
/// automatically or replay a command across connections.
@MainActor public final class GlideDuplexSocket {
    public enum Failure:Error {case endpoint, invalidRecord, closed}
    private final class Direct:NSObject, URLSessionTaskDelegate {
        func urlSession(_ session:URLSession, task:URLSessionTask,
                        willPerformHTTPRedirection response:HTTPURLResponse,
                        newRequest request:URLRequest,
                        completionHandler:@escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
    private let client:URLSession
    private let task:URLSessionWebSocketTask
    private let events:AsyncStream<String>
    private let output:AsyncStream<String>.Continuation
    private var sending:Task<Void,Error>?
    private var started = false
    private var closed = false
    private var failure:Error?

    public init(request:URLRequest) throws {
        guard let url = request.url, let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.fragment == nil,
              url.scheme == "wss" || (url.scheme == "ws" && ["127.0.0.1","::1"].contains(host))
        else {throw Failure.endpoint}
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        client = URLSession(configuration:config,delegate:Direct(),delegateQueue:nil)
        task = client.webSocketTask(with:request)
        task.maximumMessageSize = 2_097_152
        (events,output) = AsyncStream.makeStream(of:String.self)
    }

    deinit {output.finish();client.invalidateAndCancel()}

    /// Enqueue approved observations or individual execution receipts in order.
    /// Encoding failure aborts the connection instead of silently losing evidence.
    public func publish<T:Encodable>(_ event:T) {
        guard !closed else {return}
        do {output.yield(String(decoding:try JSONEncoder().encode(event),as:UTF8.self))}
        catch {failure = error;cancel()}
    }

    // The engine has already encoded and validated this JSON envelope.
    func publishJSON(_ data:Data) {
        guard !closed else {return}
        output.yield(String(decoding:data,as:UTF8.self))
    }

    // No additional observations or commands are allowed after a terminal
    // result. Flush already queued receipts without waiting for a peer reply.
    func finishSending() async throws {
        guard !closed, let sending else {throw Failure.closed}
        closed = true
        output.finish()
        try await sending.value
        if let failure {throw failure}
    }

    public func cancel() {
        closed = true
        output.finish()
        task.cancel(with:.goingAway,reason:nil)
    }

    static func record(_ bytes:Data) throws -> Data? {
        guard !bytes.contains(10), !bytes.contains(13),
              let object = try JSONSerialization.jsonObject(with:bytes) as? [String:Any]
        else {throw Failure.invalidRecord}
        if let finish = object["finish"] {
            guard object.count == 1, CFGetTypeID(finish as CFTypeRef) == CFBooleanGetTypeID(),
                  finish as? Bool == true else {throw Failure.invalidRecord}
            return nil
        }
        return bytes + Data([10])
    }

    /// Each message is one independently committed JSON object. The reader
    /// must only admit work. Execution runs on the session's own scheduler.
    public func run(admit:(Data) throws -> Void, drain:() async throws -> Void) async throws {
        if let failure {throw failure}
        guard !started, !closed else {throw Failure.closed}
        started = true
        task.resume()
        let writer = Task { [events,task] in
            do {
                for await event in events {
                    try Task.checkCancellation()
                    try await task.send(.string(event))
                }
            } catch {
                self.failure = error
                task.cancel()
                throw error
            }
        }
        sending = writer
        defer {sending = nil;writer.cancel();cancel();client.invalidateAndCancel()}
        try await withTaskCancellationHandler {
            do {
                while true {
                    let bytes:Data
                    switch try await task.receive() {
                    case .string(let value): bytes = Data(value.utf8)
                    case .data(let value): bytes = value
                    @unknown default: throw Failure.invalidRecord
                    }
                    try Task.checkCancellation()
                    guard !closed else {throw Failure.closed}
                    guard let line = try Self.record(bytes) else {break}
                    try admit(line)
                }
                try await drain()
                closed = true
                output.finish()
                try await writer.value
                try Task.checkCancellation()
                if let failure {throw failure}
                task.cancel(with:.normalClosure,reason:nil)
            } catch {
                try Task.checkCancellation()
                throw failure ?? error
            }
        } onCancel: { [task] in task.cancel() }
    }
}
