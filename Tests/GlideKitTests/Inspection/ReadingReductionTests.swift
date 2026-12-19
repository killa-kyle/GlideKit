import XCTest
import GlideKit

final class ReadingReductionTests:XCTestCase {
    func testSourceBoundDecimalOperations() throws {
        let pair = try XCTUnwrap(GlideReadingReduction(readings:["A":"Value · ‎1,003.12","B":"-2.10 items"],
            locale:Locale(identifier:"en_US")))
        XCTAssertEqual(pair.result(.highest),"Highest — A (1003.12)")
        XCTAssertEqual(pair.result(.lowest),"Lowest — B (-2.1)")
        XCTAssertEqual(pair.result(.absoluteDifference),"Absolute difference — 1005.22")
        XCTAssertEqual(pair.result(.sum),"Sum — 1001.02")
        let tie = try XCTUnwrap(GlideReadingReduction(readings:["A":"1.020,3","B":"1020,30","C":"9,8"],
            locale:Locale(identifier:"de_DE")))
        XCTAssertEqual(tie.result(.highest),"Highest — A, B (1020.3)")
        XCTAssertNil(tie.result(.absoluteDifference))
    }

    func testRejectAmbiguousOperands() {
        for value in ["n/a","1 2","2-4","10.2.3","52%","1.5K","1,3","9e2","~5 of 8"] {
            XCTAssertNil(GlideReadingReduction(readings:["A":value,"B":"11"],locale:Locale(identifier:"en_US")),value)
        }
    }
}

extension ReadingReductionTests {
    func testVisibleComparisonsBoundToBothReadings() throws {
        let values = try XCTUnwrap(GlideReadingReduction.VisibleNumbers(
            visible:["Upper 1,200.5","Lower −7","Extra 123"],document:"Lower -7. Upper 1,200.5. Hidden 800.",
            locale:Locale(identifier:"en_US")))
        XCTAssertEqual(values.comparisons(source:["‎1,020"]), "1020 > -7, 1020 < 1200.5")
        XCTAssertEqual(values.comparisons(source:["−7"]), "-7 = -7, -7 < 1200.5")
        XCTAssertNil(values.comparisons(source:["32%"]))
        XCTAssertNil(values.comparisons(source:["1","2"]))
        XCTAssertNil(GlideReadingReduction.VisibleNumbers(visible:["900"],document:"1900"))
    }
}
