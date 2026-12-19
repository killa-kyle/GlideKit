import XCTest
@testable import GlideKit

final class ResponseSteeringTests:XCTestCase {
    private final class Recorder:@unchecked Sendable {
        // The state machine calls this synchronously on the test thread.
        var started = [UUID]()
        var completed = [UUID]()
        func event(_ event:GlideResponseSteering.Event) {
            if case .started(let token) = event {started.append(token)}
            if case .completed(let token) = event {completed.append(token)}
        }
    }

    func testRetiredParentNeverEscapesAndOnlySuccessorCanComplete() throws {
        for terminal in ["response.incomplete","response.completed"] {
            let record = Recorder()
            var state = GlideResponseSteering {record.event($0)}
            let input = try GlideVisionInput(prompt:"fresh")
            XCTAssertFalse(try state.admit("response.created",["response":["id":"a"]]))
            let parent = try XCTUnwrap(record.started.first)
            let message = try state.submit(input,on:parent)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(message.utf8)) as? [String:Any])
            XCTAssertEqual(json["type"] as? String,"response.steer")
            XCTAssertEqual(json["previous_response_id"] as? String,"a")
            XCTAssertThrowsError(try state.submit(input,on:parent))
            XCTAssertFalse(try state.admit("response.output_text.delta",[:]))
            XCTAssertFalse(try state.admit("response.steer.accepted",["steer":["id":"s","previous_response_id":"a"]]))
            XCTAssertFalse(try state.admit(terminal,["response":["id":"a","status":"completed","incomplete_details":["reason":"steered"]]]))
            XCTAssertTrue(record.completed.isEmpty)
            XCTAssertFalse(try state.admit("response.created",["response":["id":"b"]]))
            XCTAssertThrowsError(try state.submit(input,on:parent))
            XCTAssertTrue(try state.admit("response.output_text.delta",[:]))
            XCTAssertTrue(try state.admit("response.completed",["response":["id":"b","status":"completed"]]))
            XCTAssertEqual(record.completed,[record.started[1]])
            XCTAssertThrowsError(try state.submit(input,on:record.started[1]))
        }
    }

    func testMismatchedAndUnsupportedSteeringFailClosed() throws {
        let record = Recorder()
        var state = GlideResponseSteering {record.event($0)}
        _ = try state.admit("response.created",["response":["id":"parent"]])
        _ = try state.submit(GlideVisionInput(prompt:"fresh"),on:record.started[0])
        XCTAssertThrowsError(try state.admit("response.steer.accepted",["steer":["previous_response_id":"wrong","id":"s"]]))
        XCTAssertThrowsError(try state.admit("response.completed",["response":["id":"wrong"]]))
        XCTAssertThrowsError(try state.admit("response.steer.failed",["error":["code":"steering_not_supported"]])) {
            XCTAssertEqual($0 as? GlideResponseSteering.Failure,.unsupported)
        }
        XCTAssertThrowsError(try state.admit("response.steer.pending",[:]))
        XCTAssertTrue(record.completed.isEmpty)
    }
}
