import XCTest
import GlideKit

final class PlanningTests: XCTestCase {
    func testLegacyAndTimedTurns() throws {
        var session = GlideEngineSession(goal:"Draft")
        let first = try session.submit(observation:"ready")
        XCTAssertNil(first.context)
        XCTAssertFalse(first.prompt.contains("task_ms"))
        try session.admit(.init(operation:.inspect,app:"Editor"),for:first)
        try session.report("Observed",for:first)
        let timing = GlidePlanningContext(elapsed:.seconds(2),frameTime:.milliseconds(1900),
            previousRequest:.milliseconds(431),heldModifiers:[.shift,.command])
        let next = try session.submit(observation:"empty",context:timing)
        XCTAssertEqual(next.context,timing)
        XCTAssertTrue(next.prompt.contains("task_ms=2000 agent_held_modifiers=shift+command frame_ms=1900 previous_request_ms=431"))
        XCTAssertTrue(next.prompt.contains("Observed"))
        XCTAssertThrowsError(try session.report("stale",for:first))
        XCTAssertFalse(session.context().prompt.contains("modifiers"))
        XCTAssertTrue(session.context(heldModifiers:[]).prompt.contains("modifiers=none"))
    }

    func testPrefixAndCancelledTurn() throws {
        var session = GlideEngineSession(goal:"Draft")
        let first = try session.submit(observation:"empty")
        let decision = GlideDecision(operation:.act,app:"Editor",actions:["press a","press b"])
        try session.admit(decision,for:first)
        XCTAssertThrowsError(try session.report("invalid",for:first,completedActions:3))
        XCTAssertTrue(session.receipts.isEmpty)
        try session.report("first key confirmed",for:first,completedActions:1)
        XCTAssertEqual(session.receipts.first?.completed,1)
        XCTAssertEqual(session.receipts.first?.decision,decision)
        let next = try session.submit(observation:"a")
        XCTAssertTrue(next.prompt.contains("completed 1/2"))
        XCTAssertTrue(next.prompt.contains("press a"))
        XCTAssertFalse(next.prompt.contains("press b"))
        XCTAssertThrowsError(try session.admit(decision,for:next))
        session.stop()
        XCTAssertThrowsError(try session.admit(.init(operation:.act,app:"Editor",actions:["press b"]),for:next))
    }

    func testSchemaMatchesAdmission() throws {
        let fields = try XCTUnwrap(GlideDesktopPrompt.schema["properties"] as? [String:Any])
        let actions = try XCTUnwrap(fields["actions"] as? [String:Any])
        XCTAssertEqual(actions["maxItems"] as? Int,GlideDecision.actionLimit)
        var session = GlideEngineSession(goal:"Draft")
        let turn = try session.submit(observation:GlideDesktopPrompt.initialObservation)
        let keys = Array(repeating:"press a", count:GlideDecision.actionLimit)
        XCTAssertThrowsError(try session.admit(.init(operation:.act,app:"Editor",actions:keys+keys),for:turn))
        try session.admit(.init(operation:.act,app:"Editor",actions:keys),for:turn)
        try session.report("No input",for:turn,completedActions:0)
        XCTAssertEqual(session.receipts.first?.issued,false)
    }

    func testOcclusionKeepsControlNumbers() throws {
        let window = CGRect(x:50,y:100,width:300,height:200)
        let controls = [1,2].compactMap { n in
            GlideControlMap.Control(number:n,action:"press",label:String(n),
                screenBounds:CGRect(x:70,y:120,width:20,height:10),window:window)
        }
        let prompt = GlideDesktopPrompt.window(app:"Editor",facts:"empty",
            controls:[.init(number:1,label:"Hidden"),.init(number:2,label:"Draft",editable:true)],
            map:GlideControlMap(size:window.size,controls:controls),unavailable:[1])
        XCTAssertFalse(prompt.contains("Hidden"))
        XCTAssertFalse(prompt.contains("control 1 center"))
        XCTAssertTrue(prompt.contains("fill 2"))
        XCTAssertTrue(prompt.contains("control 2 center (30,25)"))
    }
}
