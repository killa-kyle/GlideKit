import XCTest
import GlideKit

final class CommandKindTests:XCTestCase {
    @MainActor func testDistinctReceiptsAcrossSharedHandlers() async throws {
        let kinds = GlideCommandKind.allCases
        XCTAssertEqual(Set(kinds.map(\.rawValue)).count,33)
        let batch = GlideCommandBatch(commands:kinds)
        try await batch.perform(kinds) { _,_ in }
        let data = try JSONEncoder().encode(batch.results(captured:.now))
        let receipts = try JSONDecoder().decode([GlideCommandResult].self,from:data)
        XCTAssertEqual(receipts.map(\.kind),kinds.map(Optional.some))
        XCTAssertEqual(receipts.map(\.id),batch.ids)
        XCTAssertNil(GlideCommandKind(rawValue:"task.delete"))
    }

    @MainActor func testSkippedAndLegacy() async throws {
        let batch = GlideCommandBatch(kinds:[.click,.drag,.cancelConfirmation])
        try batch.finish(batch.ids[0],status:.failed,issued:false,start:.now,elapsed:.zero)
        XCTAssertEqual(batch.results().map(\.kind),[.click,.drag,.cancelConfirmation])
        XCTAssertEqual(batch.results().map(\.status),[.failed,.skipped,.skipped])
        let legacy = GlideCommandBatch(commands:["text secret"])
        legacy.skipRemaining()
        let data = try JSONEncoder().encode(legacy.results())
        XCTAssertFalse(String(decoding:data,as:UTF8.self).contains("secret"))
        XCTAssertNil(try JSONDecoder().decode([GlideCommandResult].self,from:data)[0].kind)
    }
}
