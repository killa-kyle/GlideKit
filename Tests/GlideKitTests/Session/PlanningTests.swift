import XCTest
@testable import GlideCore

final class PlanningTests: XCTestCase {
    func testInferenceRecoveryPreservesCommittedInput() throws {
        let write = GlideDecision(operation:.act,app:"Editor",actions:["type hello"])
        var session = GlideEngineSession(goal:"Write hello")
        let first = try session.submit(observation:"empty editor")
        XCTAssertTrue(session.canRecoverInference(for:first))
        try session.admit(write,for:first)
        XCTAssertFalse(session.canRecoverInference(for:first))
        try session.report("Verified editor contains hello",for:first,completedActions:1)
        let next = try session.submit(observation:"hello")
        XCTAssertTrue(session.canRecoverInference(for:next))
        try session.admit(.init(operation:.inspect,app:"Current"),for:next)
        try session.report("Partial decision discarded. No new input issued.",for:next)
        let fresh = try session.submit(observation:"hello")
        XCTAssertTrue(fresh.prompt.contains("type hello"))
        XCTAssertThrowsError(try session.admit(write,for:fresh))

        var uncertain = GlideEngineSession(goal:"Write hello")
        let pending = try uncertain.submit(observation:"empty editor")
        try uncertain.admit(write,for:pending)
        try uncertain.report("Delivery uncertain",for:pending,issued:true)
        let after = try uncertain.submit(observation:"unknown")
        XCTAssertFalse(uncertain.canRecoverInference(for:after))
    }

    func testKeyboardFocusIsReportedOnlyWhenObserved() {
        func prompt(_ focus:Bool?) -> String {
            GlideDesktopPrompt.window(app:"Editor",facts:"",controls:[],editableFocus:focus)
        }
        XCTAssertFalse(prompt(nil).contains("Keyboard focus"))
        XCTAssertTrue(prompt(false).contains("no editable target"))
        XCTAssertTrue(prompt(true).contains("Keyboard focus: editable"))
    }

    func testObservationReusesSpaceAndMarksOmissions() {
        let passage = "Start " + String(repeating:"é",count:300) + " end"
        let blocks = ["A",passage,"B"]
        let all = GlideDesktopPrompt.excerpts(blocks,budget:passage.count+5)
        XCTAssertFalse(all.omitted)
        XCTAssertEqual(all.text,"A\n"+passage+"\nB\n")
        let clipped = GlideDesktopPrompt.excerpts(blocks,budget:32)
        XCTAssertTrue(clipped.omitted)
        XCTAssertEqual(clipped.text.count,32)
        XCTAssertTrue(clipped.text.hasPrefix("A\nStart "))
        XCTAssertTrue(clipped.text.contains(" … "))
        XCTAssertTrue(clipped.text.hasSuffix(" end\nB\n"))
        for size in 0...15 {
            let small = GlideDesktopPrompt.excerpts(blocks,budget:size)
            XCTAssertTrue(small.omitted)
            XCTAssertLessThanOrEqual(small.text.count,size)
        }
    }

    func testLiteralInsertionKeepsSeparatorsInsideText() throws {
        let value = "Keep this; then click here\npress return"
        let action = try GlideEngineCommand.textAction(value)
        XCTAssertEqual(GlideEngineCommand.multilineLiteral(action),value)
        XCTAssertEqual(try GlideEngineCommand.textAction("One sentence."),"type \"One sentence.\"")
        let long = String(repeating:"a",count:479) + "\n" + String(repeating:"é",count:500)
        let encoded = try GlideEngineCommand.textAction(long)
        XCTAssertEqual(GlideEngineCommand.multilineLiteral(encoded),long)
        XCTAssertTrue(GlideEngineCommand.fitsAction(encoded))
        XCTAssertFalse(GlideEngineCommand.fitsAction(String(repeating:"x",count:501)))
        XCTAssertNoThrow(try GlideEngineCommand.textAction(String(repeating:"a",count:5993)))
        for unsafe in ["", "x\"; press return", "a\r\nb", String(repeating:"a",count:5994),String(repeating:"é",count:2997)] {
            XCTAssertThrowsError(try GlideEngineCommand.textAction(unsafe))
        }
    }

    func testStoppedBatchDoesNotAssertZeroDelivery() {
        let prompt = GlideDesktopPrompt.window(app:"Editor",facts:"",controls:[],rejectedBatch:["press return"])
        XCTAssertFalse(prompt.contains("No input reached"))
        XCTAssertTrue(prompt.contains("delivery receipts"))
    }

    func testCompactKeysExpandBeforeApproval() throws {
        func expand(_ actions:[String]) throws -> [String] {
            try GlideDesktopPrompt.expandedPlan(.init(operation:.act, app:"Editor", actions:actions)).actions
        }
        XCTAssertEqual(try expand(["press escape","keys a8+.","press return"]),
                       ["press escape","press a","press 8","press +","press .","press return"])
        XCTAssertEqual(try expand(["keys "+String(repeating:"1",count:36)]).count,36)
        for item in ["keys ", "keys x y", "keys a\nb", "keys ×", "keys "+String(repeating:"1",count:36)] {
            XCTAssertThrowsError(try expand(["press a",item]))
        }
        XCTAssertEqual(try expand(["type \"keys abc\""]),["type \"keys abc\""])
        XCTAssertTrue(try GlideDesktopPrompt.expandedPlan(.init(operation:.open,app:"Editor",actions:["keys abc"])).actions.isEmpty)
    }

    func testDeliveryDistinguishesIssuedAndCompleted() {
        let id = UUID()
        let summary = GlideDesktopPrompt.delivery([
            .init(id:id,completed:false,inputIssued:true,captureToReadyMS:31,readyToStartMS:4,executionMS:8),
            .init(id:UUID(),completed:true,inputIssued:true,captureToReadyMS:31,readyToStartMS:20,executionMS:9)])
        XCTAssertEqual(summary,"completed=1/2 issued=2 capture_to_ready_ms=31 ready_to_start_ms=4 sum_execution_ms=17")
        XCTAssertEqual(GlideDesktopPrompt.delivery([]),"completed=0/0 issued=0")
    }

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
            controls:[.init(number:1,label:"Hidden"),.init(number:2,label:"Draft",editable:true),
                      .init(number:3,label:"Below viewport")],
            map:GlideControlMap(size:window.size,controls:controls),unavailable:[1])
        XCTAssertFalse(prompt.contains("Hidden"))
        XCTAssertFalse(prompt.contains("Below viewport"))
        XCTAssertTrue(prompt.contains("Scroll or navigate"))
        XCTAssertFalse(prompt.contains("control 1 center"))
        XCTAssertTrue(prompt.contains("fill 2"))
        XCTAssertTrue(prompt.contains("control 2 center (30,25)"))
    }
}

final class ContinuationTests: XCTestCase {
    private let actions = (0..<29).map { "click item \($0)" }
    func testExactlyOnceAcrossThreeObservations() throws {
        var session = GlideEngineSession(goal:"Process selected items")
        var clock = GlideObservationClock()
        let target = UUID()
        var turn = try session.submit(observation:"Ready")
        var batch = try session.admitPlan(.init(operation:.act,app:"Editor",actions:actions),
            for:turn,from:clock.observe(target:target))
        var delivered = [String]()
        for size in [12,12,5] {
            XCTAssertEqual(batch.actions.count,size)
            delivered += batch.actions
            XCTAssertThrowsError(try session.admitNext(for:turn,from:clock.observe(target:target),verifiedProgress:true))
            try session.report("confirmed",for:turn,completedActions:size)
            let old = turn
            turn = try session.submit(observation:"updated")
            XCTAssertThrowsError(try session.admitNext(for:old,from:clock.observe(target:target),verifiedProgress:true))
            let next = try session.admitNext(for:turn,from:clock.observe(target:target),verifiedProgress:true)
            if let next {batch = next} else {XCTAssertEqual(size,5)}
        }
        XCTAssertEqual(delivered,actions)
        XCTAssertEqual(session.remainingActionCount,0)
        XCTAssertEqual(session.receipts.map(\.number),[0,1,2])
    }

    func testFinalKeyCheckpointRequiresVerifiedTerminalPressSlice() throws {
        for tail in [["press 2"], ["click Next"], Array(repeating:"press 2",count:13)] {
            var session = GlideEngineSession(goal:"Edit")
            var clock = GlideObservationClock()
            let target = UUID()
            let turn = try session.submit(observation:"Ready")
            let plan = Array(repeating:"press 1",count:12) + tail
            _ = try session.admitPlan(.init(operation:.act,app:"Editor",actions:plan),
                                      for:turn,from:clock.observe(target:target))
            XCTAssertNil(session.finalKeyCheckpoint)
            try session.report("changed",for:turn,completedActions:12)
            let next = try session.submit(observation:"Changed")
            let fresh = clock.observe(target:target)
            let batch = try XCTUnwrap(session.admitNext(for:next,from:fresh,verifiedProgress:true))
            XCTAssertEqual(session.finalKeyCheckpoint,tail == ["press 2"] ? fresh : nil)
            var cancelled = session
            cancelled.stop()
            XCTAssertNil(cancelled.finalKeyCheckpoint)
            try session.report("receipt",for:next,completedActions:batch.actions.count)
            XCTAssertNil(session.finalKeyCheckpoint)
        }
    }

    func testFenceFailuresRetireUnsentActions() throws {
        for reason in ["partial","unknown","same","session","window","sheet","progress","cancel","discard"] {
            var session = GlideEngineSession(goal:"Process selected items")
            var clock = GlideObservationClock(), other = GlideObservationClock()
            let target = UUID()
            let source = clock.observe(target:target)
            let turn = try session.submit(observation:"Ready")
            _ = try session.admitPlan(.init(operation:.act,app:"Editor",actions:actions),for:turn,from:source)
            if reason == "unknown" {try session.report("unknown",for:turn,issued:true)}
            else {try session.report("checkpoint",for:turn,completedActions:reason == "partial" ? 6 : 12)}
            let next = try session.submit(observation:"new")
            var fresh = clock.observe(target:reason == "window" ? UUID() : target,overlay:reason == "sheet" ? .sheet:nil)
            if reason == "same" {fresh = source}
            if reason == "session" {fresh = other.observe(target:target)}
            if reason == "discard" {session.discardContinuation()}
            if reason == "cancel" {
                session.stop()
                XCTAssertThrowsError(try session.admitNext(for:next,from:fresh,verifiedProgress:true))
            } else {
                XCTAssertNil(try session.admitNext(for:next,from:fresh,verifiedProgress:reason != "progress"),reason)
                XCTAssertNil(try session.admitNext(for:next,from:clock.observe(target:target),verifiedProgress:true))
            }
            XCTAssertEqual(session.remainingActionCount,0)
        }
    }

    func testNavigationNeverCarriesUnobservedInput() {
        for op in [GlideDecision.Operation.open, .inspect] {
            let mixed = GlideDecision(operation:op,app:"Editor",window:"Draft",actions:["press return"])
            XCTAssertEqual(GlideDesktopPrompt.groundedDecision(mixed),GlideDecision(operation:op,app:"Editor",window:"Draft"))
        }
    }

    func testInvalidTailDoesNotAdmitPrefix() throws {
        var session = GlideEngineSession(goal:"Draft")
        var clock = GlideObservationClock()
        let source = clock.observe(target:UUID())
        let turn = try session.submit(observation:"ready")
        for invalid in [actions + [""], actions + actions] {
            XCTAssertThrowsError(try session.admitPlan(.init(operation:.act,app:"Editor",actions:invalid),for:turn,from:source))
        }
        try session.admit(.init(operation:.inspect,app:"Editor"),for:turn)
        XCTAssertEqual(session.remainingActionCount,0)
    }
}
