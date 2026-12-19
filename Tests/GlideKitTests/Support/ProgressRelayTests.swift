import XCTest
import GlideKit

final class ProgressRelayTests:XCTestCase {
    @MainActor func testReadContinuesWhileFirstCallbackSuspends() async throws {
        let (entered,start) = AsyncStream<Void>.makeStream()
        let (finished,end) = AsyncStream<Void>.makeStream()
        var output = ""
        let result = try await GlideProgressRelay.run(progress:{ fragment in
            if output.isEmpty {
                start.yield(())
                for await _ in finished {break}
            }
            output += fragment
        },receive:{ publish in
            publish("a")
            for await _ in entered {break}
            publish("b")
            end.yield(())
            return 7
        })
        XCTAssertEqual(result,7)
        XCTAssertEqual(output,"ab")
    }

    func testConsumerFailureCancelsTransport() async throws {
        enum Stop:Error {case stale}
        do {
            _ = try await GlideProgressRelay.run(progress:{ _ in throw Stop.stale },receive:{ publish in
                publish("retired")
                try await Task.sleep(for:.seconds(5))
                return 1
            })
            XCTFail("Accepted a stale response")
        } catch Stop.stale {}
    }
}
