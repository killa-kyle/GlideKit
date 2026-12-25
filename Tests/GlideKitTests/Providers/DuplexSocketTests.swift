import ImageIO
import XCTest
@testable import GlideCore

final class DuplexSocketTests:XCTestCase {
    @MainActor func testMessageBoundary() async throws {
        let record = Data(#"{"sequence":0,"inspect":"App"}"#.utf8)
        XCTAssertEqual(try GlideDuplexSocket.record(record),record + Data([10]))
        XCTAssertNil(try GlideDuplexSocket.record(Data(#"{"finish":true}"#.utf8)))
        for value in ["{}\n{}", "[]", "{", #"{"finish":1}"#, #"{"finish":true,"sequence":1}"#] {
            XCTAssertThrowsError(try GlideDuplexSocket.record(Data(value.utf8)))
        }
    }

    @MainActor func testEndpointAndCancel() async throws {
        for url in ["ws://example.org","wss://name@example.org","https://example.org"] {
            XCTAssertThrowsError(try GlideDuplexSocket(request:URLRequest(url:URL(string:url)!)))
        }
        let socket = try GlideDuplexSocket(request:URLRequest(url:URL(string:"ws://127.0.0.1")!))
        socket.cancel()
        do {
            try await socket.run(admit:{_ in XCTFail()},drain:{XCTFail()})
            XCTFail()
        } catch GlideDuplexSocket.Failure.closed {}
    }
}

extension DuplexSocketTests {
    @MainActor func testDecisionAndEvidenceMustBothMatch() async throws {
        let binding = GlideDuplexEngine.Binding(decision:UUID(),evidence:UUID())
        var record = binding.message("command")
        record["command"] = ["operation":"inspect"]
        func decode() throws -> Data? {try binding.command(JSONSerialization.data(withJSONObject:record))}
        XCTAssertNotNil(try decode())
        record["evidence"] = UUID().uuidString
        XCTAssertNil(try decode())
        record["evidence"] = binding.evidence.uuidString
        record["decision"] = UUID().uuidString
        XCTAssertNil(try decode())
        record["command"] = "partial"
        XCTAssertThrowsError(try decode())
    }
}

extension DuplexSocketTests {
    @MainActor func testProgressIsOrderedAndIsolatedByEvidence() async throws {
        let id = GlideDuplexEngine.Binding(decision:UUID(),evidence:UUID())
        var stream = GlideDuplexEngine.Progress()
        func fragment(_ index:Int,_ value:String,old:Bool = false) throws -> GlideDuplexEngine.Preview? {
            var event = id.message("delta")
            if old {event["evidence"] = UUID().uuidString}
            event["sequence"] = index
            event["fragment"] = value
            return try stream.consume(JSONSerialization.data(withJSONObject:event),for:id)
        }
        XCTAssertNil(try fragment(0,#"{"command":"inspect","destination":"Cal"#)?.destination)
        XCTAssertNil(try fragment(1,#"endar","#,old:true))
        XCTAssertThrowsError(try fragment(0,"duplicate"))
        XCTAssertThrowsError(try fragment(2,"gap"))
        XCTAssertThrowsError(try fragment(1,""))
        XCTAssertEqual(try fragment(1,#"culator","#)?.destination,"Calculator")
        XCTAssertNil(try fragment(2,#""steps":[]}"#)?.destination)
        stream = .init()
        XCTAssertNil(try fragment(0,#"culator","#)?.destination)
    }
}

extension DuplexSocketTests {
    @MainActor func testIndependentReadsRequireEveryFreshReceipt() async throws {
        var reads = GlideDuplexEngine.Reads()
        reads.allowed = ["First","Second"]
        XCTAssertThrowsError(try reads.request("Outside"))
        XCTAssertThrowsError(try reads.resolve([]))
        try reads.request("First")
        try reads.request("Second")
        XCTAssertThrowsError(try reads.request("First"))
        let second = try reads.complete("Second")
        XCTAssertThrowsError(try reads.resolve([second]))
        XCTAssertThrowsError(try reads.complete("Second"))
        let first = try reads.complete("First")
        XCTAssertThrowsError(try reads.resolve([first,first]))
        XCTAssertThrowsError(try reads.resolve([first,UUID()]))
        XCTAssertEqual(try reads.resolve([first,second]),["First","Second"])
        XCTAssertEqual(try reads.resolve([second,first]),["Second","First"])
    }
}

extension DuplexSocketTests {
    func testExecutionPreviewScalesAndPreservesAspectRatio() throws {
        let context = try XCTUnwrap(CGContext(data:nil,width:1536,height:864,bitsPerComponent:8,
            bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue))
        let jpeg = try XCTUnwrap(GlideDuplexEngine.encodePreview(try XCTUnwrap(context.makeImage())))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData,nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source,0,nil))
        XCTAssertEqual(image.width,768)
        XCTAssertEqual(image.height,432)
        XCTAssertNoThrow(try GlideVisionInput(prompt:"preview",jpeg:jpeg))
    }
}
