import XCTest
@testable import GlideCore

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

    func testProvisionalOutputKeepsOriginalBindingAcrossSteering() throws {
        var state = GlideResponseSteering {_ in}
        XCTAssertNil(state.fragment("early"))
        _ = try state.admit("response.created",["response":["id":"parent"]])
        let delayed = try XCTUnwrap(state.fragment("old"))
        XCTAssertNil(state.fragment(""))
        XCTAssertEqual(state.fragment("tail")?.sequence,1)
        let revision = UUID()
        _ = try state.submit(GlideVisionInput(prompt:"changed"),on:delayed.response,evidence:revision)
        XCTAssertNil(state.fragment("late"))
        _ = try state.admit("response.steer.accepted",["steer":["previous_response_id":"parent","id":"accepted"]])
        _ = try state.admit("response.completed",["response":["id":"parent"]])
        _ = try state.admit("response.created",["response":["id":"child"]])
        let current = try XCTUnwrap(state.fragment("new"))
        XCTAssertNotEqual(current.response,delayed.response)
        XCTAssertEqual(current.sequence,0)
        XCTAssertEqual(current.evidence,revision)
        XCTAssertNil(delayed.evidence)
        _ = try state.admit("response.completed",["response":["id":"child","status":"completed"]])
        XCTAssertNil(state.fragment("after"))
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

    func testSteerDuringReadRequiresExactReceiptsEvenAfterResponseEnd() throws {
        let call = GlideFunctionStream.Call(id:"r",name:"inspect",arguments:Data("{}".utf8))
        for late in [false,true] {
            let record = Recorder()
            var state = GlideResponseSteering(inspecting:true) {record.event($0)}
            XCTAssertTrue(try state.admit("response.created",["response":["id":"parent"]]))
            let token = try XCTUnwrap(record.started.first)
            let input = try GlideVisionInput(prompt:"new")
            if !late {_ = try state.submit(input,on:token)}
            XCTAssertTrue(try state.admit("response.output_item.done",[:]))
            XCTAssertTrue(try state.admit("response.completed",["response":["id":"parent","status":"completed"]]))
            if late {_ = try state.submit(input,on:token)}
            let receipt = ["previous_response_id":"parent","id":"u"]
            XCTAssertFalse(try state.admit("response.steer.accepted",["steer":receipt]))
            XCTAssertThrowsError(try state.finishInspections())
            func pending(_ id:String) -> [String:Any] {
                ["steer":receipt,"reason":"waiting_for_required_input",
                 "required_input":[["type":"function_call_output","name":"inspect","call_id":id]]]
            }
            XCTAssertThrowsError(try state.confirmResults(pending("other"),calls:[call]))
            try state.confirmResults(pending("r"),calls:[call])
            XCTAssertTrue(state.waitingForResults)
            XCTAssertThrowsError(try state.confirmResults(pending("r"),calls:[call]))
            try state.finishInspections()
            XCTAssertTrue(record.completed.isEmpty)
            XCTAssertThrowsError(try state.submit(input,on:token))
        }
    }

    func testOnlyMatchedFailedSuccessorCanReissueLocalInputOnce() throws {
        let record = Recorder()
        var state = GlideResponseSteering {record.event($0)}
        _ = try state.admit("response.created",["response":["id":"p"]])
        _ = try state.submit(GlideVisionInput(prompt:"new evidence"),on:record.started[0])
        let receipt = ["previous_response_id":"p","id":"u"]
        _ = try state.admit("response.steer.accepted",["steer":receipt])
        let body = Data(#"{"model":"example","input":["old"],"stream":true}"#.utf8)
        func failure(_ parent:String = "p",_ id:String = "u",_ code:String = "successor_creation_failed") -> [String:Any] {
            ["type":"response.steer.failed","error":["code":code],
             "steer":["previous_response_id":parent,"id":id,"input":"foreign"]]
        }
        XCTAssertThrowsError(try state.explicitSuccessor(failure(),body:body))
        _ = try state.admit("response.completed",["response":["id":"p","status":"completed"]])
        XCTAssertThrowsError(try state.explicitSuccessor(failure("other"),body:body))
        XCTAssertThrowsError(try state.explicitSuccessor(failure("p","wrong"),body:body))
        XCTAssertNil(try state.explicitSuccessor(failure("p","u","other"),body:body))
        let message = try XCTUnwrap(state.explicitSuccessor(failure(),body:body))
        let event = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(message.utf8)) as? [String:Any])
        XCTAssertEqual(event["type"] as? String,"response.create")
        XCTAssertEqual(event["previous_response_id"] as? String,"p")
        XCTAssertEqual(event["model"] as? String,"example")
        XCTAssertTrue(message.contains("new evidence"))
        XCTAssertFalse(message.contains("old") || message.contains("foreign"))
        XCTAssertThrowsError(try state.explicitSuccessor(failure(),body:body))
        _ = try state.admit("response.created",["response":["id":"next"]])
        _ = try state.admit("response.completed",["response":["id":"next","status":"completed"]])
        XCTAssertEqual(record.completed,[record.started[1]])
    }
}

extension ResponseSteeringTests {
    func testRetiredDecisionRequiresMatchedNonexecutionReceiptOnlyOnce() throws {
        let record = Recorder()
        var state = GlideResponseSteering {record.event($0)}
        _ = try state.admit("response.created",["response":["id":"parent"]])
        _ = try state.submit(GlideVisionInput(prompt:"fresh evidence"),on:record.started[0])
        XCTAssertThrowsError(try state.finishDecision())
        let ack = ["id":"update","previous_response_id":"parent"]
        _ = try state.admit("response.steer.accepted",["steer":ack])
        let call = ["type":"function_call","call_id":"old","name":"decide","status":"completed"]
        XCTAssertFalse(try state.admit("response.output_item.done",["item":call]))
        let response:[String:Any] = ["id":"parent","status":"completed","output":[call]]
        XCTAssertFalse(try state.admit("response.completed",["response":response]))
        let body = Data(#"{"model":"example","input":["old evidence"]}"#.utf8)
        func event(_ id:String) -> [String:Any] {
            ["type":"response.steer.pending","reason":"waiting_for_required_input","steer":ack,
             "required_input":[["type":"function_call_output","call_id":id,"name":"decide"]]]
        }
        XCTAssertThrowsError(try state.declineWithheld(event("other"),tool:"decide",body:body))
        XCTAssertThrowsError(try state.declineWithheld(event("old"),tool:"different",body:body))
        let result = try state.declineWithheld(event("old"),tool:"decide",body:body)
        let request = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(result.utf8)) as? [String:Any])
        let input = try XCTUnwrap(request["input"] as? [[String:String]])
        XCTAssertEqual(request["previous_response_id"] as? String,"parent")
        XCTAssertEqual(input.count,1)
        XCTAssertEqual(input.first?["call_id"],"old")
        XCTAssertTrue(input.first?["output"]?.contains("No input issued") == true)
        XCTAssertFalse(result.contains("old evidence") || result.contains("fresh evidence"))
        XCTAssertThrowsError(try state.declineWithheld(event("old"),tool:"decide",body:body))
        _ = try state.admit("response.created",["response":["id":"next"]])
        try state.finishDecision()
        XCTAssertEqual(record.completed,[record.started[1]])
        XCTAssertThrowsError(try state.submit(GlideVisionInput(prompt:"late"),on:record.started[1]))
    }
}
