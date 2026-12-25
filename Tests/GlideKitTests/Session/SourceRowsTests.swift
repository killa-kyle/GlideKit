import XCTest
@testable import GlideCore

final class SourceRowsTests: XCTestCase {
    func testOnlyPositiveCrossRowContradictions() {
        var rows = GlideSourceRows(request: "Copy the delivery date")
        rows.observe(["PO-107 | May 2, 2025", "PO-108 | May 12, 2025"])
        guard case .pending(let key, _) = rows.check("PO-107\n12 May 2025"),
              case .verified(let corrected) = rows.check("PO-107 2025-05-02")
        else { return XCTFail("Missing check or correction") }
        XCTAssertEqual(key, corrected)
        XCTAssertNil(rows.check("PO-107 and PO-108, due May 12, 2025"))
        XCTAssertNil(rows.check("PO-107 May 22, 2025"))
        rows.observe(["PO-107 | May 12, 2025"])
        XCTAssertNil(rows.check("PO-107 May 12, 2025"))
    }

    func testVersionRowsAndExplicitOverride() {
        let source = ["v2.1.0 | Jan. 21, 2025", "v2.1.1 | Feb. 19, 2025"]
        var rows = GlideSourceRows(request: "Check the date")
        rows.observe(source)
        guard case .pending = rows.check("2.1.1 January 21, 2025") else { return XCTFail() }
        var explicit = GlideSourceRows(request: "Move it to January 21, 2025")
        explicit.observe(source)
        XCTAssertNil(explicit.check("2.1.1 2025-01-21"))
    }
}
