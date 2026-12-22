#if SWIFT_PACKAGE
import GlideHarness
import GlideToolLoop
#endif
import Foundation

/// Provider-independent OpenAI-compatible Chat Completions SSE adapter
/// (works with OpenAI API, OpenRouter, Ollama, vLLM, LM Studio, Anthropic bridges, etc.).
public actor GlideChatAgentProvider: GlideToolChoiceProvider {
    public struct Configuration: Sendable {
        public let endpoint: URL
        public let model: String
        public let apiKey: String
        public let timeout: TimeInterval
        public let maxRetainedImages: Int

        public init(
            endpoint: URL,
            model: String,
            apiKey: String = "",
            timeout: TimeInterval = 60,
            maxRetainedImages: Int = 3
        ) {
            self.endpoint = endpoint
            self.model = model
            self.apiKey = apiKey
            self.timeout = timeout
            self.maxRetainedImages = maxRetainedImages
        }
    }

    private let config: Configuration
    private let session: URLSession
    private var stopped = false

    public init(config: Configuration, session: URLSession? = nil) {
        self.config = config
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.httpShouldSetCookies = false
            cfg.httpCookieAcceptPolicy = .never
            cfg.urlCredentialStorage = nil
            cfg.urlCache = nil
            self.session = URLSession(configuration: cfg)
        }
    }

    public func resetConnection() async { stopped = false }
    public func stop() async { stopped = true }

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
        let pruned = GlideTranscriptItem.pruningImages(transcript, keepingLatest: config.maxRetainedImages)
        let messages = Self.encodeMessages(instructions: instructions, items: pruned)
        let wireTools: [[String: Any]] = try tools.map { tool in
            [
                "type": "function",
                "function": [
                    "name": tool.name,
                    "description": tool.description,
                    "parameters": try tool.parametersObject()
                ] as [String: Any]
            ]
        }

        let body: [String: Any] = [
            "model": config.model,
            "messages": messages,
            "tools": wireTools,
            "tool_choice": toolChoice.rawValue,
            "stream": true,
            "stream_options": ["include_usage": true]
        ]

        var request = URLRequest(url: config.endpoint, timeoutInterval: config.timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if !config.apiKey.isEmpty {
            request.setValue("Bearer " + config.apiKey, forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (stream, response) = try await session.bytes(for: request)
        defer { stream.task.cancel() }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let kind: GlideProviderRejection = status == 429 ? .limit :
                (status == 401 || status == 403) ? .access :
                (500...599).contains(status) ? .unavailable : .failed
            throw GlideAgentError.providerRejected(kind, "HTTP \(status)")
        }

        var textBuffer = ""
        var partialCalls: [Int: (id: String, name: String, args: String)] = [:]
        var usage: GlideResponseUsage?
        var firstTokenFired = false

        for try await line in stream.lines {
            try Task.checkCancellation()
            guard !stopped else { throw GlideAgentError.cancelled }
            guard line.hasPrefix("data:") else { continue }
            let raw = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if raw == "[DONE]" { break }
            guard let json = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else { continue }

            if let u = json["usage"] as? [String: Any] {
                var normalized = u
                if normalized["input_tokens"] == nil { normalized["input_tokens"] = u["prompt_tokens"] }
                if normalized["output_tokens"] == nil { normalized["output_tokens"] = u["completion_tokens"] }
                usage = GlideResponseUsage(response: ["usage": normalized])
            }

            guard let choices = json["choices"] as? [[String: Any]],
                  let delta = choices.first?["delta"] as? [String: Any] else { continue }

            if let content = delta["content"] as? String, !content.isEmpty {
                if !firstTokenFired { firstTokenFired = true; await onFirstToken() }
                textBuffer += content
                await onTextDelta(content)
            }
            if let toolDeltas = delta["tool_calls"] as? [[String: Any]] {
                if !firstTokenFired { firstTokenFired = true; await onFirstToken() }
                for td in toolDeltas {
                    let idx = td["index"] as? Int ?? 0
                    var entry = partialCalls[idx] ?? ("", "", "")
                    if let id = td["id"] as? String, !id.isEmpty { entry.id = id }
                    if let fn = td["function"] as? [String: Any] {
                        if let name = fn["name"] as? String, !name.isEmpty { entry.name += name }
                        if let args = fn["arguments"] as? String { entry.args += args }
                    }
                    partialCalls[idx] = entry
                }
            }
        }

        let orderedCalls: [GlideToolCall] = partialCalls.keys.sorted().compactMap { idx in
            guard let entry = partialCalls[idx], !entry.id.isEmpty, !entry.name.isEmpty else { return nil }
            return GlideToolCall(id: entry.id, name: entry.name, arguments: Data(entry.args.utf8))
        }
        for call in orderedCalls {
            await onToolCall(call)
        }
        return GlideProviderTurn(text: textBuffer, toolCalls: orderedCalls, usage: usage)
    }

    static func encodeMessages(instructions: String, items: [GlideTranscriptItem]) -> [[String: Any]] {
        var messages: [[String: Any]] = [["role": "system", "content": instructions]]
        for item in items {
            switch item {
            case .user(let text, let images):
                if images.isEmpty {
                    messages.append(["role": "user", "content": text])
                } else {
                    var parts: [[String: Any]] = [["type": "text", "text": text]]
                    for img in images {
                        if !img.label.isEmpty { parts.append(["type": "text", "text": img.label]) }
                        parts.append(["type": "image_url", "image_url": ["url": img.dataURL]])
                    }
                    messages.append(["role": "user", "content": parts])
                }
            case .assistant(let text, let toolCalls):
                var msg: [String: Any] = ["role": "assistant"]
                if !text.isEmpty { msg["content"] = text }
                if !toolCalls.isEmpty {
                    msg["tool_calls"] = toolCalls.map { call -> [String: Any] in
                        [
                            "id": call.id,
                            "type": "function",
                            "function": [
                                "name": call.name,
                                "arguments": String(decoding: call.arguments, as: UTF8.self)
                            ] as [String: Any]
                        ]
                    }
                }
                messages.append(msg)
            case .toolResult(let r):
                messages.append(["role": "tool", "tool_call_id": r.callID, "content": r.providerOutput])
                if !r.images.isEmpty {
                    var parts: [[String: Any]] = [["type": "text", "text": "Observed images from tool result \(r.callID):"]]
                    for img in r.images {
                        if !img.label.isEmpty { parts.append(["type": "text", "text": img.label]) }
                        parts.append(["type": "image_url", "image_url": ["url": img.dataURL]])
                    }
                    messages.append(["role": "user", "content": parts])
                }
            }
        }
        return messages
    }
}
