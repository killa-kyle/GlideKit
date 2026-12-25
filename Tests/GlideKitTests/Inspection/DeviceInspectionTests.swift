#if canImport(FoundationModels)
import FoundationModels
import XCTest
@testable import GlideCore

final class DeviceInspectionTests:XCTestCase {
    func testPrefixWaitsForEarlierProperties() throws {
        guard #available(macOS 26.0,*) else {throw XCTSkip("Requires Foundation Models")}
        let data = try GeneratedContent(json:#"{"source0":"skip","source1":"inspect","source2":"ins"#)
        XCTAssertEqual(GlideDeviceInference.inspectionPrefix(data,count:3),[false,true])
    }

    @MainActor func testInspectionPassDeliversOnceAndRetiresBufferedNames() async throws {
        let pass = GlideInspectionSelection {emit in emit("First");emit("Second");emit("Third")}
        let first = try await pass.next()
        let second = try await pass.next()
        XCTAssertEqual(first,"First")
        XCTAssertEqual(second,"Second")
        pass.cancel()
        do {_ = try await pass.next();XCTFail("Cancelled read escaped")}
        catch is CancellationError {}
    }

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
