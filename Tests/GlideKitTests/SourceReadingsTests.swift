import XCTest
@testable import GlideKit

final class SourceReadingsTests:XCTestCase {
    func testChangedSourceNeedsNewSelectionEvenWhenLabelSurvives() async throws {
        let original = GlideSourceReadings(["A":"10\n20","B":"30"])
        let selected = try await original.resolve(["A":"S1R1","B":"S2R1"]) {
            ["A":"20\n10","B":"30"]
        }
        XCTAssertEqual(selected.unchanged,["B":"30"])
        XCTAssertEqual(selected.unresolved,["A":["S1R1":"20","S1R2":"10"]])
    }

    func testLabelsCannotCrossSourcesOrSilentlyLoseEvidence() async throws {
        let original = GlideSourceReadings(["A":"10","B":"30"])
        let selected = try await original.resolve(["A":"S2R1","B":"missing"])
        XCTAssertTrue(selected.unchanged.isEmpty)
        XCTAssertEqual(selected.unresolved.count,2)
        do {
            _ = try await original.resolve(["A":"S1R1","B":"S2R1"]) {["A":"10","C":"30"]}
            XCTFail("Rebound a missing source")
        } catch GlideSourceReadings.Failure.changedScope {}
    }

    func testMaskedAndEmptyLabelsAreNotEvidence() {
        let sources = GlideSourceReadings(["A":"—\nDocument [occupied]\n[Partial view]\nReading = 54"])
        XCTAssertEqual(sources.entries(for:"A").map(\.text),["Reading = 54"])
    }

    func testCancellationInsideRefreshInvalidatesSelection() async throws {
        let original = GlideSourceReadings(["A":"10"])
        let job = Task {
            try await original.resolve(["A":"S1R1"]) {
                withUnsafeCurrentTask {$0?.cancel()}
                return ["A":"10"]
            }
        }
        do {_ = try await job.value;XCTFail("Returned a canceled reading")}
        catch is CancellationError {}
    }
}
