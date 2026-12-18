import XCTest
@testable import GlideKit

final class CaptureDetailTests: XCTestCase {
    func testReadableDetailPreservesWideTextAndCapsCost() {
        typealias Detail = GlideWindowCapture.Detail
        let wide = CGRect(x:0,y:0,width:1858,height:1057)
        XCTAssertEqual(Detail.readable.dimension(wide.height),1056)
        XCTAssertEqual(Detail.readable.dimension(wide.width),1858)
        XCTAssertEqual(Detail.preview.dimension(wide.height),1057)
        XCTAssertEqual(Detail.readable.dimension(1),1)
        let compact = CGRect(x:0,y:0,width:800,height:600)
        XCTAssertEqual(Detail.readable.scale(for:wide,native:2),1)
        XCTAssertEqual(Detail.preview.scale(for:wide,native:2),1280.0/1858)
        XCTAssertEqual(Detail.readable.scale(for:compact,native:2),Detail.preview.scale(for:compact,native:2))
        XCTAssertEqual(Detail.readable.scale(for:compact,native:1),1)
        XCTAssertEqual(Detail.readable.scale(for:CGRect(x:0,y:0,width:900,height:3840),native:2),0.5)
    }
}
