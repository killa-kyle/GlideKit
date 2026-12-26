#if SWIFT_PACKAGE
import GlideHarness
import GlideToolLoop
#endif
import Foundation

/// Persistent OpenAI Responses WebSocket provider supporting GPT-6 Luna via
/// ChatGPT OAuth as well as standard OpenAI API keys.
///
/// Features:
/// - Streams completed `function_call` items via `onToolCall` while generation continues.
/// - Reuses one warm WebSocket with `previous_response_id` across turns.
/// - Transparently reconnects and replays the image-pruned local transcript on
///   socket drop or token refresh (without ever replaying committed side effects).
public actor GlideResponsesProvider: GlideToolChoiceProvider, GlideSubmissionAwareProvider, GlideReadbackProvider {
    public nonisolated let acceptsIncrementalReadbacks: Bool
    /// Application payload sizes, excluding transport headers and compression.
    /// A nil sent size means that the WebSocket did not acknowledge the send.
    public struct Exchange: Sendable {
        public let incremental: Bool
        public let retry: Bool
        public let sentBytes: Int?
        public let receivedBytes: Int
        public let messages: Int
        public let elapsedMS: Double
    }

    public struct Configuration: Sendable {
        public let endpoint: URL
        public let model: String
        public let reasoningEffort: String?
        public let steeringEffort: String?
        /// Optional same-endpoint model for user corrections. A model change
        /// starts a fresh response chain with the runtime's replay transcript.
        public let steeringModel: String?
        public let timeout: Duration
        public let maxRetainedImages: Int
        /// One sample per transport attempt, including silent retries and interruptions.
        /// Nil usage means the provider did not supply a receipt.
        public let onAttempt: (@Sendable (_ retry: Bool, _ usage: GlideResponseUsage?) -> Void)?
        public let appendReadbacks: Bool
        public let onExchange: (@Sendable (Exchange) -> Void)?
        public let tokenProvider: @Sendable () async throws -> String

        public init(
            endpoint: URL = URL(string: "wss://api.openai.com/v1/responses")!,
            model: String,
            reasoningEffort: String? = "low",
            steeringEffort: String? = nil,
            steeringModel: String? = nil,
            timeout: Duration = .seconds(60),
            maxRetainedImages: Int = 3,
            onAttempt: (@Sendable (Bool, GlideResponseUsage?) -> Void)? = nil,
            appendReadbacks: Bool = false,
            onExchange: (@Sendable (Exchange) -> Void)? = nil,
            tokenProvider: @escaping @Sendable () async throws -> String
        ) {
            self.endpoint = endpoint
            self.model = model
            self.reasoningEffort = reasoningEffort
            self.steeringEffort = steeringEffort
            self.steeringModel = steeringModel
            self.timeout = timeout
            self.maxRetainedImages = maxRetainedImages
            self.onAttempt = onAttempt
            self.appendReadbacks = appendReadbacks
            self.onExchange = onExchange
            self.tokenProvider = tokenProvider
        }
    }

    private let config: Configuration
    private let session: URLSession
    private var socket: URLSessionWebSocketTask?
    private var socketToken: String?
    private var previousResponseID: String?
    private var stopped = false
    private var steering = false

    public func beginSubmission(steering: Bool) {
        let prior = submissionModel
        self.steering = steering
        if prior != submissionModel { closeSocket() }
    }

    var submissionModel: String {
        guard steering, let override = config.steeringModel?.trimmingCharacters(in: .whitespacesAndNewlines),
              !override.isEmpty else { return config.model }
        return override
    }

    var submissionEffort: String? {
        steering ? (config.steeringEffort ?? config.reasoningEffort) : config.reasoningEffort
    }

    public init(config: Configuration, session: URLSession? = nil) {
        self.config = config
        self.acceptsIncrementalReadbacks = config.appendReadbacks
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.httpShouldSetCookies = false
            cfg.httpCookieAcceptPolicy = .never
            cfg.urlCredentialStorage = nil
            cfg.urlCache = nil
            cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: cfg)
        }
    }

    deinit {
        socket?.cancel(with: .goingAway, reason: nil)
    }

    /// Pre-warm the authenticated WebSocket upgrade without sending any prompt.
    public func prepare() async {
        guard !stopped, socket == nil else { return }
        guard let token = try? await config.tokenProvider() else { return }
        guard !stopped, socket == nil else { return }
        _ = openSocket(token: token)
    }

    public func resetConnection() async {
        stopped = false
        closeSocket()
    }

    public func stop() async {
        stopped = true
        closeSocket()
    }

    private func openSocket(token: String) -> URLSessionWebSocketTask {
        var req = URLRequest(url: config.endpoint, timeoutInterval: 45)
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let task = session.webSocketTask(with: req)
        task.maximumMessageSize = 8_388_608
        task.resume()
        socket = task
        socketToken = token
        return task
    }

    private func closeSocket() {
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        socketToken = nil
        previousResponseID = nil
    }

    public func runTurn(
        toolChoice: GlideToolChoice,
        instructions: String,
        tools: [GlideToolDefinition],
        transcript: [GlideTranscriptItem],
        incremental: [GlideTranscriptItem],
        onToolCall: @escaping @Sendable (GlideToolCall) async -> Void,
        onTextDelta: @escaping @Sendable (String) async -> Void,
        onFirstToken: @escaping @Sendable () async -> Void
    ) async throws -> GlideProviderTurn {
        guard !stopped else { throw GlideAgentError.cancelled }

        // Retry once transparently on a silent transport/socket drop before any output arrived.
        var lastError: Error = GlideAgentError.transport("Connection closed.")
        for attempt in 0...1 {
            try Task.checkCancellation()
            let token = try await config.tokenProvider()
            try Task.checkCancellation()

            // If token rotated or socket died, start fresh with full pruned transcript.
            if socket == nil || socket?.state != .running || socketToken != token {
                closeSocket()
            }

            let useIncremental = previousResponseID != nil && !incremental.isEmpty && attempt == 0
            let itemsToSend = useIncremental
                ? incremental
                : GlideTranscriptItem.pruningImages(transcript, keepingLatest: config.maxRetainedImages)
            let payload = try Self.buildCreateEvent(
                model: submissionModel,
                reasoningEffort: submissionEffort,
                instructions: instructions,
                tools: tools,
                items: itemsToSend,
                previousResponseID: useIncremental ? previousResponseID : nil,
                toolChoice: toolChoice
            )

            let task = socket ?? openSocket(token: token)
            var receivedAnyOutput = false
            var receipt: GlideResponseUsage?
            let started = ContinuousClock.now
            var sent = false
            var bytes = 0
            var messages = 0
            defer {
                if let report = config.onExchange {
                    let elapsed = started.duration(to: .now).components
                    report(Exchange(incremental: useIncremental, retry: attempt > 0,
                                    sentBytes: sent ? payload.utf8.count : nil,
                                    receivedBytes: bytes, messages: messages,
                                    elapsedMS: Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15))
                }
                config.onAttempt?(attempt > 0, receipt)
            }

            do {
                let turn = try await performExchange(
                    task: task,
                    payload: payload,
                    onSend: { sent = true },
                    onReceive: { bytes += $0; messages += 1 },
                    onReceipt: { receipt = $0 },
                    onAnyOutput: { receivedAnyOutput = true },
                    onToolCall: onToolCall,
                    onTextDelta: onTextDelta,
                    onFirstToken: onFirstToken
                )
                return turn
            } catch is CancellationError {
                closeSocket()
                throw CancellationError()
            } catch let err as GlideAgentError {
                closeSocket()
                // Only retry a silent transport or transient unavailable failure when no tool call/text arrived.
                let retryable: Bool
                switch err {
                case .transport: retryable = true
                case .providerRejected(.invalidRequest, _) where useIncremental && acceptsIncrementalReadbacks:
                    // A server that rejects local function history gets one clean
                    // replay of canonical evidence, only before any model output.
                    retryable = incremental.contains { item in
                        guard case .assistant(_, let calls) = item else { return false }
                        return calls.contains { $0.name == "observation_refresh" && $0.id.hasPrefix("refresh_") }
                    }
                case .providerRejected(let kind, _): retryable = (kind == .unavailable || kind == .failed)
                default: retryable = false
                }
                if attempt == 0 && !receivedAnyOutput && retryable && !stopped {
                    lastError = err
                    continue
                }
                throw err
            } catch {
                closeSocket()
                if attempt == 0 && !receivedAnyOutput && !stopped {
                    lastError = error
                    continue
                }
                throw GlideAgentError.transport(error.localizedDescription)
            }
        }
        throw lastError
    }

    private func performExchange(
        task: URLSessionWebSocketTask,
        payload: String,
        onSend: () -> Void,
        onReceive: (Int) -> Void,
        onReceipt: (GlideResponseUsage) -> Void,
        onAnyOutput: () -> Void,
        onToolCall: @escaping @Sendable (GlideToolCall) async -> Void,
        onTextDelta: @escaping @Sendable (String) async -> Void,
        onFirstToken: @escaping @Sendable () async -> Void
    ) async throws -> GlideProviderTurn {
        let deadline = ContinuousClock.now.advanced(by: config.timeout)
        let watchdog = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            task.cancel(with: .goingAway, reason: nil)
        }
        defer { watchdog.cancel() }

        return try await withTaskCancellationHandler {
            try await task.send(.string(payload))
            onSend()

            var textBuffer = ""
            var calls: [GlideToolCall] = []
            var seenCallIDs = Set<String>()
            var firstTokenFired = false

            while true {
                try Task.checkCancellation()
                guard !stopped else { throw GlideAgentError.cancelled }
                guard ContinuousClock.now < deadline else { throw GlideAgentError.timedOut }

                let rawData: Data
                switch try await task.receive() {
                case .string(let s): rawData = Data(s.utf8)
                case .data(let d): rawData = d
                @unknown default: throw GlideAgentError.transport("Unsupported WebSocket frame.")
                }

                onReceive(rawData.count)
                try Task.checkCancellation()
                guard !stopped, socket === task else { throw GlideAgentError.cancelled }
                guard ContinuousClock.now < deadline else { throw GlideAgentError.timedOut }

                guard let event = try JSONSerialization.jsonObject(with: rawData) as? [String: Any],
                      let type = event["type"] as? String else {
                    throw GlideAgentError.transport("Malformed event JSON.")
                }

                switch type {
                case "response.output_text.delta":
                    guard let delta = event["delta"] as? String else { continue }
                    if !delta.isEmpty {
                        onAnyOutput()
                        if !firstTokenFired {
                            firstTokenFired = true
                            await onFirstToken()
                        }
                        textBuffer += delta
                        await onTextDelta(delta)
                    }

                case "response.function_call_arguments.delta":
                    onAnyOutput()
                    if !firstTokenFired {
                        firstTokenFired = true
                        await onFirstToken()
                    }

                case "response.output_item.done":
                    guard let item = event["item"] as? [String: Any],
                          item["type"] as? String == "function_call",
                          let callID = item["call_id"] as? String, !callID.isEmpty,
                          let name = item["name"] as? String, !name.isEmpty,
                          let argsString = item["arguments"] as? String else {
                        continue
                    }
                    guard seenCallIDs.insert(callID).inserted else { continue }
                    onAnyOutput()
                    if !firstTokenFired {
                        firstTokenFired = true
                        await onFirstToken()
                    }
                    let call = GlideToolCall(id: callID, name: name, arguments: Data(argsString.utf8))
                    calls.append(call)
                    await onToolCall(call)

                case "response.completed":
                    guard let response = event["response"] as? [String: Any],
                          let responseID = response["id"] as? String, !responseID.isEmpty else {
                        throw GlideAgentError.transport("Missing completed response metadata.")
                    }
                    previousResponseID = responseID
                    let usage = (response["usage"] is [String: Any]) ? GlideResponseUsage(response: response) : nil

                    if let usage { onReceipt(usage) }
                    // Backfill final text or any calls that were only present in the terminal object.
                    if let output = response["output"] as? [[String: Any]] {
                        var finalText = ""
                        for item in output {
                            let kind = item["type"] as? String
                            if kind == "function_call",
                               let callID = item["call_id"] as? String, !callID.isEmpty,
                               let name = item["name"] as? String, !name.isEmpty,
                               let args = item["arguments"] as? String,
                               seenCallIDs.insert(callID).inserted {
                                let call = GlideToolCall(id: callID, name: name, arguments: Data(args.utf8))
                                calls.append(call)
                                await onToolCall(call)
                            } else if kind == "message",
                                      item["role"] as? String == "assistant",
                                      item["phase"] as? String != "commentary",
                                      let parts = item["content"] as? [[String: Any]] {
                                for part in parts where part["type"] as? String == "output_text" {
                                    if let t = part["text"] as? String { finalText += t }
                                }
                            }
                        }
                        if !finalText.isEmpty {
                            textBuffer = finalText
                        }
                    }

                    return GlideProviderTurn(text: textBuffer, toolCalls: calls, usage: usage)

                case "error", "response.failed", "response.incomplete", "response.refusal.done":
                    if let response = event["response"] as? [String: Any], response["usage"] is [String: Any] {
                        onReceipt(GlideResponseUsage(response: response))
                    }
                    let rejection = GlideProviderRejection.classify(type, event)
                    let errObj = (event["error"] ?? (event["response"] as? [String: Any])?["error"]) as? [String: Any]
                    let detail = errObj?["message"] as? String ?? ""
                    throw GlideAgentError.providerRejected(rejection, detail)

                default:
                    continue
                }
            }
        } onCancel: {
            task.cancel(with: .goingAway, reason: nil)
        }
    }

    /// Encode `response.create` event for the OpenAI Responses WebSocket API.
    public static func buildCreateEvent(
        model: String,
        reasoningEffort: String?,
        instructions: String,
        tools: [GlideToolDefinition],
        items: [GlideTranscriptItem],
        previousResponseID: String?,
        toolChoice: GlideToolChoice = .auto
    ) throws -> String {
        let wireTools: [[String: Any]] = try tools.map { tool in
            [
                "type": "function",
                "name": tool.name,
                "description": tool.description,
                "parameters": try tool.parametersObject()
            ]
        }

        let wireInput = encodeItems(items)
        var event: [String: Any] = [
            "type": "response.create",
            "model": model,
            "store": false,
            "instructions": instructions,
            "tools": wireTools,
            "tool_choice": toolChoice.rawValue,
            "parallel_tool_calls": true,
            "input": wireInput
        ]
        if let reasoningEffort, !reasoningEffort.isEmpty {
            event["reasoning"] = ["effort": reasoningEffort]
        }
        if let previousResponseID {
            event["previous_response_id"] = previousResponseID
        }

        let data = try JSONSerialization.data(withJSONObject: event, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    static func encodeItems(_ items: [GlideTranscriptItem]) -> [[String: Any]] {
        var result: [[String: Any]] = []
        for item in items {
            switch item {
            case .user(let text, let images):
                var content: [[String: Any]] = [["type": "input_text", "text": text]]
                for img in images {
                    if !img.label.isEmpty {
                        content.append(["type": "input_text", "text": img.label])
                    }
                    content.append(["type": "input_image", "detail": "auto", "image_url": img.dataURL])
                }
                result.append(["role": "user", "content": content])

            case .assistant(let text, let toolCalls):
                if !text.isEmpty {
                    result.append([
                        "type": "message",
                        "role": "assistant",
                        "content": [["type": "output_text", "text": text]]
                    ])
                }
                for call in toolCalls {
                    result.append([
                        "type": "function_call",
                        "call_id": call.id,
                        "name": call.name,
                        "arguments": String(decoding: call.arguments, as: UTF8.self)
                    ])
                }

            case .toolResult(let r):
                if r.images.isEmpty {
                    result.append([
                        "type": "function_call_output",
                        "call_id": r.callID,
                        "output": r.providerOutput
                    ])
                } else {
                    var content: [[String: Any]] = [["type": "input_text", "text": r.providerOutput]]
                    for img in r.images {
                        if !img.label.isEmpty {
                            content.append(["type": "input_text", "text": img.label])
                        }
                        content.append(["type": "input_image", "detail": "auto", "image_url": img.dataURL])
                    }
                    result.append([
                        "type": "function_call_output",
                        "call_id": r.callID,
                        "output": content
                    ])
                }
            }
        }
        return result
    }
}
