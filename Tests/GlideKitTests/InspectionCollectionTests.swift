import XCTest
import GlideKit

final class InspectionCollectionTests:XCTestCase {
    @MainActor func testConcurrentReadsRemainOrdered() async throws {
        let (started,signal) = AsyncStream<Void>.makeStream()
        let (ready,release) = AsyncStream<Void>.makeStream()
        let pass = GlideInspectionSelection { emit in
            emit("first")
            for await _ in started {break}
            emit("second")
        }
        let values = try await pass.collect(required:["second","first"]) { name in
            if name == "first" {
                signal.yield()
                for await _ in ready {break}
            } else {release.yield()}
            return name
        }
        XCTAssertEqual(values,["first","second"])
    }

    @MainActor func testMissingDuplicateAndUnknownNeverPublish() async throws {
        for names in [["a"],["a","a"],["a","other"],[]] {
            let pass = GlideInspectionSelection {emit in for name in names {emit(name)}}
            do {
                _ = try await pass.collect(required:["a","b"]) {name in
                    XCTAssertEqual(name,"a")
                    return name
                }
                XCTFail("Accepted incomplete scope")
            } catch is GlideInspectionSelection.CollectionFailure {}
        }
    }
}
