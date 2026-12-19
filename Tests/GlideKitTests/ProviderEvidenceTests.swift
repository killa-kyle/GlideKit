import XCTest
import GlideKit

final class ProviderEvidenceTests:XCTestCase {
    @MainActor func testNoLostPartialObservationsBeforePermit() async throws {
        let first = UUID(), second = UUID(), token = UUID()
        var writes = [GlideProviderEvidence.Batch]()
        let pipe = GlideProviderEvidence(initial:UUID()) { id,batch in
            XCTAssertEqual(id,token)
            writes.append(batch)
        }
        try pipe.append(GlideVisionInput(prompt:"first"),evidence:first)
        try pipe.append(GlideVisionInput(prompt:"second"),evidence:second)
        XCTAssertThrowsError(try pipe.requireCurrent(second))
        pipe.open(token)
        try await pipe.finish(matching:second)
        XCTAssertEqual(writes.count,1)
        XCTAssertEqual(writes.first?.revisions,[first,second])
        XCTAssertEqual(writes.first?.input.content.compactMap{$0["text"]},["first","second"])
        XCTAssertThrowsError(try pipe.append(GlideVisionInput(prompt:"late"),evidence:UUID()))
    }

    @MainActor func testContinuousWriterPreservesUpdatesDuringUpload() async throws {
        let a = UUID(), b = UUID(), token = UUID()
        let (began,started) = AsyncStream<Void>.makeStream()
        let (wait,release) = AsyncStream<Void>.makeStream()
        var sent = [UUID]()
        let pipe = GlideProviderEvidence(initial:UUID()) { writer,batch in
            XCTAssertEqual(writer,token)
            sent.append(batch.evidence)
            if batch.evidence == a {
                started.finish()
                for await _ in wait {}
            }
        }
        pipe.openContinuous(token)
        try pipe.append(GlideVisionInput(prompt:"a"),evidence:a)
        for await _ in began {}
        try pipe.append(GlideVisionInput(prompt:"b"),evidence:b)
        XCTAssertThrowsError(try pipe.requireCurrent(a))
        release.finish()
        try await pipe.finish(matching:b)
        XCTAssertEqual(sent,[a,b])
    }

    @MainActor func testOldCompletionCannotBorrowNewerID() async throws {
        let old = UUID()
        let pipe = GlideProviderEvidence(initial:old) { _,_ in }
        pipe.openContinuous(UUID())
        try pipe.append(GlideVisionInput(prompt:"new"),evidence:UUID())
        do {try await pipe.finish(matching:old); XCTFail()}
        catch GlideProviderEvidence.Failure.stale {}
    }
}
