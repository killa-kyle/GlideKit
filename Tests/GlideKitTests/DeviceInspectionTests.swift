#if canImport(FoundationModels)
import FoundationModels
import XCTest
@testable import GlideKit

final class DeviceInspectionTests:XCTestCase {
    func testSourceBoundary() throws {
        guard #available(macOS 26.0,*) else {throw XCTSkip("Requires Foundation Models")}
        let allowed = ["Mail","Mail Plus"]
        func selection(_ json:String) throws -> String? {
            GlideDeviceInference.completedInspection(try GeneratedContent(json:json),allowed:allowed)
        }
        XCTAssertNil(try selection(#"{"source0":"insp"#))
        XCTAssertEqual(try selection(#"{"source0":"inspect","source1":"sk"#),"Mail")
        XCTAssertEqual(try selection(#"{"source0":"skip","source1":"inspect"}"#),"Mail Plus")
        XCTAssertNil(try selection(#"{"source0":"skip","source1":"skip"}"#))
        XCTAssertNil(try selection(#"{"source1":"inspect"}"#))
        XCTAssertNil(try selection(#"{"source0":"other","source1":"inspect"}"#))
    }
}
#endif
