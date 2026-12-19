import XCTest
@testable import GlideKit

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
