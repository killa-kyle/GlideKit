import XCTest
@testable import GlideCore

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

    @MainActor func testChangeDuringConclusionReplacesOnlyChangedSource() async throws {
        var live = ["A":"10","B":"20"]
        var recoveries = [String]()
        var proposals = [String]()
        let result = try await GlideSourceReadings(live).conclude(
            labels:["A":"S1R1","B":"S2R1"],refresh:{live},select:{ name,rows in
                recoveries.append(name)
                return rows.values.first
            },summarize:{ readings in
                let value = try XCTUnwrap(readings["A"]) + "/" + XCTUnwrap(readings["B"])
                proposals.append(value)
                live["B"] = "30"
                return value
            })
        XCTAssertEqual(result,"10/30")
        XCTAssertEqual(proposals,["10/20","10/30"])
        XCTAssertEqual(recoveries,["B"])
    }

    @MainActor func testChangeDuringSelectionNeverReachesSummary() async throws {
        var live = ["A":"20"]
        var summaries = [String]()
        let result = try await GlideSourceReadings(["A":"10"]).conclude(
            labels:["A":"S1R1"],refresh:{live},select:{ _,rows in
                live["A"] = "30"
                return rows.values.first
            },summarize:{ values in
                let value = try XCTUnwrap(values["A"])
                summaries.append(value)
                return value
            })
        XCTAssertEqual(summaries,["30"])
        XCTAssertEqual(result,"30")
    }

    @MainActor func testUnstableOrReplacedSourceCannotReturnAConclusion() async throws {
        for replace in [false,true] {
            var live = ["A":"10"]
            do {
                _ = try await GlideSourceReadings(live).conclude(labels:["A":"S1R1"],refresh:{live},
                    select:{ _,rows in rows.values.first },summarize:{ _ in
                        live = replace ? ["B":"10"] : ["A":live["A"] == "10" ? "20" : "30"]
                        return "stale"
                    })
                XCTFail("Stale answer escaped")
            } catch GlideSourceReadings.Failure.changedScope {XCTAssertTrue(replace)}
            catch GlideSourceReadings.ConclusionError.unstable {XCTAssertFalse(replace)}
        }
    }

    func testSelectorCannotInventEvidence() async throws {
        do {
            _ = try await GlideSourceReadings(["A":"10"]).conclude(labels:["A":"missing"],refresh:nil,
                select:{ _,_ in "11" },summarize:{ _ in XCTFail(); return "" })
            XCTFail()
        } catch GlideSourceReadings.ConclusionError.missing(let name) {XCTAssertEqual(name,"A")}
    }
}
