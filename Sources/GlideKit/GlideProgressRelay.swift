import Foundation

/// Keep a socket reader independent of main-actor work. Only provisional
/// progress goes through the relay. Committed commands and receipts stay on
/// the execution channel. Join the consumer before admitting a final result.
public enum GlideProgressRelay {
    public static func run<Value:Sendable>(
        firstChunk:@escaping @Sendable () async -> Void = {},
        progress:@escaping @MainActor @Sendable (String) async throws -> Void,
        receive: @escaping @Sendable (@Sendable (String) -> Void) async throws -> Value
    ) async throws -> Value {
        let (events,writer) = AsyncStream<String>.makeStream()
        return try await withThrowingTaskGroup(of:Value?.self) { group in
            group.addTask {
                defer {writer.finish()}
                let result = try await receive {writer.yield($0)}
                return .some(result)
            }
            group.addTask {
                var started = false
                for await event in events {
                    try Task.checkCancellation()
                    try await progress(event)
                    if !started {started = true;await firstChunk()}
                }
                try Task.checkCancellation()
                return nil
            }
            defer {writer.finish(); group.cancelAll()}
            var result:Value?
            for try await next in group {
                if let next {result = .some(next)}
            }
            try Task.checkCancellation()
            guard let result else {throw CancellationError()}
            return result
        }
    }
}
