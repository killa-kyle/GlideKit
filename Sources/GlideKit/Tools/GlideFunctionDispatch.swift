import Foundation

extension GlideFunctionStream {
    public struct Receipt:Sendable {
        public let call:Call
        public let received:ContinuousClock.Instant
        public let started:ContinuousClock.Instant
        public let finished:ContinuousClock.Instant
        public let result:String
    }

    private struct Submission:Sendable {
        let call:Call
        let received:ContinuousClock.Instant
    }

    /// Use only for independent tools where output_item.done is a commit.
    /// With commandLines, each validated newline commits one command instead.
    /// The reader continues during native work. A terminal copy never executes.
    /// An error can follow real input. Persist each receipt in the host and never
    /// retry the batch on failure. Revalidate scope and target inside perform.
    public static func dispatch(
        events:AsyncThrowingStream<Data,Error>, allowing:Set<String>,
        scheduler:GlideCommandScheduler,
        arrayTool:String? = nil,
        commandLines:Bool = false,
        lineFormat:GlideCommandLines.Format = .responses,
        usage:@escaping @Sendable (GlideResponseUsage)->Void = {_ in},
        perform:@escaping @MainActor (Call) async throws -> String,
        receipt:@escaping @MainActor (Receipt) -> Void
    ) async throws -> ContinuousClock.Instant {
        let (pending,writer) = AsyncStream<Submission>.makeStream()
        return try await withThrowingTaskGroup(of:ContinuousClock.Instant?.self) { group in
            group.addTask {
                if let arrayTool {
                    guard allowing.contains(arrayTool), !commandLines, lineFormat == .responses else {throw Failure.invalidEvent}
                }
                var array = arrayTool.map(GlideCommandArray.init)
                var parser = GlideFunctionStream(allowing:allowing)
                var lines = GlideCommandLines(allowing:allowing,format:lineFormat)
                var accepted = [Call]()
                for try await data in events {
                    try Task.checkCancellation()
                    if commandLines || lineFormat == .chatCompletions {
                        let calls = try lines.receive(data)
                        let now = ContinuousClock.now
                        for call in calls {writer.yield(Submission(call:call,received:now))}
                        if lines.completed {
                            if let report = lines.usage {usage(report)}
                            writer.finish()
                            return now
                        }
                        continue
                    }
                    let call = try parser.receive(data)
                    if let call {accepted.append(call)}
                    if let parts = try array?.receive(data,completed:call) {
                        let now = ContinuousClock.now
                        for part in parts {writer.yield(Submission(call:part,received:now))}
                    } else if let call {writer.yield(Submission(call:call,received:.now))}
                    if parser.completed {
                        let end = ContinuousClock.now
                        guard let body = try JSONSerialization.jsonObject(with:data) as? [String:Any],
                              let response = body["response"] as? [String:Any] else {throw Failure.invalidEvent}
                        usage(GlideResponseUsage(response:response))
                        try GlideInspectionStream.validate(response,calls:accepted)
                        writer.finish()
                        return end
                    }
                }
                throw Failure.closed
            }
            group.addTask {
                for await entry in pending {
                    try Task.checkCancellation()
                    try await scheduler.withLease {
                        try Task.checkCancellation()
                        let start = ContinuousClock.now
                        let result = try await perform(entry.call)
                        receipt(Receipt(call:entry.call,received:entry.received,started:start,finished:.now,result:result))
                    }
                }
                try Task.checkCancellation()
                return nil
            }
            defer {writer.finish();group.cancelAll()}
            var terminal:ContinuousClock.Instant?
            for try await value in group {if let value {terminal = value}}
            try Task.checkCancellation()
            guard let terminal else {throw Failure.closed}
            return terminal
        }
    }

    /// Some Responses endpoints omit Content-Type even when the client
    /// explicitly negotiated SSE. Never accept a conflicting media type.
    static func accepts(_ response:HTTPURLResponse,for request:URLRequest) -> Bool {
        guard response.statusCode == 200 else {return false}
        if let mime = response.mimeType {return mime == "text/event-stream"}
        return response.value(forHTTPHeaderField:"Content-Type") == nil &&
            request.value(forHTTPHeaderField:"Accept") == "text/event-stream"
    }

    /// Responses SSE transport. Provide a host-configured session and request.
    /// The host owns credentials, redirect policy and timeouts.
    public static func dispatch(
        session:URLSession, request:URLRequest, allowing:Set<String>,
        scheduler:GlideCommandScheduler,
        arrayTool:String? = nil,
        commandLines:Bool = false,
        lineFormat:GlideCommandLines.Format = .responses,
        usage:@escaping @Sendable (GlideResponseUsage)->Void = {_ in},
        perform:@escaping @MainActor (Call) async throws -> String,
        receipt:@escaping @MainActor (Receipt) -> Void
    ) async throws -> ContinuousClock.Instant {
        let (events,writer) = AsyncThrowingStream<Data,Error>.makeStream()
        let reader = Task {
            do {
                let (stream,response) = try await session.bytes(for:request)
                defer {stream.task.cancel()}
                guard let http = response as? HTTPURLResponse, accepts(http,for:request) else {throw Failure.invalidEvent}
                for try await line in stream.lines {
                    try Task.checkCancellation()
                    guard line.hasPrefix("data:") else {continue}
                    let payload = line.dropFirst(5).trimmingCharacters(in:.whitespaces)
                    if payload == "[DONE]" {break}
                    writer.yield(Data(payload.utf8))
                }
                writer.finish()
            } catch {writer.finish(throwing:error)}
        }
        defer {reader.cancel()}
        return try await dispatch(events:events,allowing:allowing,scheduler:scheduler,arrayTool:arrayTool,commandLines:commandLines,lineFormat:lineFormat,usage:usage,perform:perform,receipt:receipt)
    }
}
