import XCTest
@testable import GlideCore

final class LatestReadTests:XCTestCase {
    @MainActor func testObsoleteReadCannotDelayReplacement() async throws {
        let pending = GlideLatestRead<String>()
        var release:CheckedContinuation<Void,Never>?
        var prior:UUID?
        let job = Task {
            try await pending.run { id in
                prior = id
                await withCheckedContinuation {release = $0}
                return "obsolete"
            }
        }
        while release == nil {await Task.yield()}
        defer {release?.resume()}
        try pending.replace { id in
            XCTAssertTrue(pending.accepts(id))
            return "current"
        }
        XCTAssertFalse(pending.accepts(try XCTUnwrap(prior)))
        let result = try await job.value
        XCTAssertEqual(result,"current")
        XCTAssertEqual(pending.replacements,1)
        XCTAssertThrowsError(try pending.replace {_ in "late"})
    }

    @MainActor func testOutdatedFailureAndParentCancellation() async throws {
        let pending = GlideLatestRead<Int>()
        var ready = false
        let job = Task {
            try await pending.run { _ in
                ready = true
                try await Task.sleep(for:.seconds(10))
                return 0
            }
        }
        while !ready {await Task.yield()}
        try pending.replace { _ in
            try await Task.sleep(for:.seconds(10))
            return 1
        }
        job.cancel()
        do {_ = try await job.value;XCTFail()} catch is CancellationError {}
        XCTAssertThrowsError(try pending.replace {_ in 2})
    }
}
