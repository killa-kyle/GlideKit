import Foundation

/// One Responses connection per goal. The caller supplies its authenticated
/// request and session. No pending command queue or automatic replay.
public actor GlideContinuousLoop {
    public enum Failure: Error { case busy, closed, invalidEvent, rejected }
    private var socket: URLSessionWebSocketTask?
    private var previous: String?
    private var active = false
    private var stopped = false

    public init() {}

    public func stop() {
        stopped = true
        reset()
    }

    private func reset() {
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        previous = nil
    }

    deinit { socket?.cancel(with: .goingAway, reason: nil) }

    /// Supply full input for a new connection and fresh observations plus
    /// all receipts since the last response for a continuation.
    public func exchange(session: URLSession, request: URLRequest, body: Data,
                         incrementalInput: Data, timeout: Duration = .seconds(40),
                         progress: (String) async throws -> Void) async throws -> Data {
        guard !stopped else { throw Failure.closed }
        guard !active else { throw Failure.busy }
        try Task.checkCancellation()
        active = true
        defer { active = false }
        let task = socket ?? session.webSocketTask(with: request)
        if socket == nil {
            socket = task
            task.maximumMessageSize = 2_097_152
            task.resume()
        }
        let deadline = Task {
            try await Task.sleep(for: timeout)
            task.cancel(with: .goingAway, reason: nil)
        }
        defer { deadline.cancel() }
        do {
            let message = try Self.create(body, previous: previous, input: incrementalInput)
            return try await withTaskCancellationHandler {
                try await task.send(.string(message))
                while true {
                    let data: Data
                    switch try await task.receive() {
                    case .string(let text): data = Data(text.utf8)
                    case .data(let bytes): data = bytes
                    @unknown default: throw Failure.invalidEvent
                    }
                    try Task.checkCancellation()
                    guard !stopped, let event = try JSONSerialization.jsonObject(with: data) as? [String:Any],
                          let type = event["type"] as? String else { throw Failure.invalidEvent }
                    switch type {
                    case "response.output_text.delta":
                        guard let delta = event["delta"] as? String else { throw Failure.invalidEvent }
                        try await progress(delta)
                    case "response.completed":
                        guard let response = event["response"] as? [String:Any],
                              response["status"] as? String == "completed",
                              let id = response["id"] as? String, !id.isEmpty else { throw Failure.invalidEvent }
                        previous = id
                        return data
                    case "error", "response.failed", "response.incomplete", "response.refusal.done":
                        throw Failure.rejected
                    default: continue
                    }
                }
            } onCancel: { task.cancel(with: .goingAway, reason: nil) }
        } catch {
            reset()
            throw error
        }
    }

    static func create(_ body: Data, previous: String?, input: Data) throws -> String {
        guard var event = try JSONSerialization.jsonObject(with: body) as? [String:Any] else {
            throw Failure.invalidEvent
        }
        event["type"] = "response.create"
        event.removeValue(forKey: "stream")
        event["previous_response_id"] = previous
        if previous != nil {
            guard let items = try JSONSerialization.jsonObject(with: input) as? [[String:Any]],
                  !items.isEmpty else { throw Failure.invalidEvent }
            event["input"] = items
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self)
    }

    /// OAuth adapter for the common open → input pair. The base schema and
    /// ordinary navigation semantics stay unchanged for existing clients.
    public static var schema: [String:Any] {
        var schema = GlideDesktopPrompt.planSchema
        var fields = schema["properties"] as? [String:Any] ?? [:]
        fields["afterOpen"] = fields["actions"]
        schema["properties"] = fields
        schema["required"] = fields.keys.sorted()
        return schema
    }

    public static let instructions = """
    Include afterOpen (array of action strings) in every decision. Default []. When opening a named app, include the next predictable keyboard actions in afterOpen if the user specified the input and it does not depend on reading the destination. For predictable keyboard entry, use ["keys abc123"] with the entire contiguous string (allowed characters a-z, 0-9, + - * / = . with no spaces). Use ASCII operators. Optional "press escape" first to clear and "press return" last to evaluate. Each character counts as one key, up to 36 including special keys. Do not split at 12. The client observes between batches. For writing into a requested blank document use one type "literal" in afterOpen. Glide will observe the destination first and drop the continuation if it cannot bind it. Keep actions empty on open. Leave afterOpen empty for all other operations, shortcuts, forms, submissions and steps requiring new information. Verify results on the next observation.
    """

    public struct Response: Decodable {
        public let afterOpen: [String]
    }
}
