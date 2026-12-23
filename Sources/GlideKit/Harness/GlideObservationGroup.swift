/// Schedule independent reads only. Async capture can overlap, while native
/// UI access remains main-actor isolated. Never publish a partial batch.
public enum GlideObservationGroup {
    @MainActor public static func read<Value>(
        count: Int, ticket: GlideInterruption.Ticket? = nil,
        capture: @escaping @MainActor (Int) async throws -> Value
    ) async throws -> [Value] {
        @Sendable func check() throws {
            try Task.checkCancellation()
            try ticket?.check()
        }
        try check()
        guard count > 0 else { return [] }
        if count == 1 {
            let value = try await capture(0)
            try check()
            return [value]
        }
        return try await withThrowingTaskGroup(of: (Int, Value).self) { group in
            var values: [Int: Value] = [:]
            var next = 0
            while values.count < count {
                try check()
                while next < count && next - values.count < 2 {
                    let index = next
                    group.addTask { @MainActor in
                        try check()
                        return (index, try await capture(index))
                    }
                    next += 1
                }
                guard let (index, value) = try await group.next() else { throw CancellationError() }
                values.updateValue(value, forKey: index)
            }
            try check()
            return (0..<count).map { values[$0]! }
        }
    }
}
