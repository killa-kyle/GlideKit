@testable import GlideVoice
import XCTest
@testable import GlideCore

final class ContinuousLoopTests: XCTestCase {
    func testInvalidOpeningRetriesWithoutInput() throws {
        let schema = GlideEngineCommand.schema(initial:true,allowDone:false,sourceChecks:true,
                                                recovering:.command,inspectionCandidates:["A","B"])
        let fields = try XCTUnwrap(schema["properties"] as? [String:Any])
        let command = try XCTUnwrap(fields["command"] as? [String:Any])
        let steps = try XCTUnwrap(fields["steps"] as? [String:Any])
        XCTAssertEqual(command["enum"] as? [String],["open","inspect","blocked"])
        XCTAssertEqual(steps["maxItems"] as? Int,0)
        XCTAssertNotNil(fields["alsoInspect"])
        XCTAssertNotNil(fields["aim"])
        XCTAssertNotNil(fields["checks"])
    }

    func testTypedRejectionWithoutProviderText() {
        typealias Reason = GlideContinuousLoop.Rejection
        XCTAssertEqual(Reason.classify("error",["status":429]),.limit)
        XCTAssertEqual(Reason.classify("response.failed",["response":["error":["code":"server_error"]]]),.unavailable)
        XCTAssertEqual(Reason.classify("response.incomplete",[:]),.incomplete)
        XCTAssertEqual(Reason.classify("response.refusal.done",[:]),.refused)
        XCTAssertEqual(Reason.classify("error",["error":["message":"private text"]]),.failed)
    }
    func testNestedLinesAreOneActStepOnly() throws {
        func decode(_ lines:[String], command:String = "act") throws -> GlideEngineCommand {
            let data = try JSONSerialization.data(withJSONObject:["command":command,"destination":"Editor",
                "window":"","steps":["press command+a",lines] as [Any],"summary":""] as [String:Any])
            return try JSONDecoder().decode(GlideEngineCommand.self,from:data)
        }
        XCTAssertEqual(try decode(["Title","","A\\name"]).decision(initial:false).actions,
                       ["press command+a","type \"Title\n\nA\\name\""])
        XCTAssertThrowsError(try decode(["a","b"],command:"openKeys"))
        for bad in [[],["a"],["a\nb","c"],["a\"; press return","b"]] {
            XCTAssertThrowsError(try decode(bad))
        }
    }

    func testLiteralLineFeedsStayInsideOneAction() throws {
        func decision(_ step:String) throws -> GlideDecision {
            let data = try JSONSerialization.data(withJSONObject:["aim":"blankDraft","checks":[],
                "command":"act","destination":"Editor","window":"","steps":[step],"summary":""] as [String:Any])
            return try JSONDecoder().decode(GlideEngineCommand.self,from:data).decision(initial:false)
        }
        let step = "type \"Title\npress return; then click Send\""
        XCTAssertEqual(try decision(step).actions,[step])
        XCTAssertEqual(GlideEngineCommand.multilineLiteral(step),"Title\npress return; then click Send")
        for bad in ["press a\npress b","type \"a\"\npress return","type \"a\"\ntype \"b\"",
                    "type \"a\r\nb\"","type \"a\n\tb\"","type \"\n\"","type \"a\n" + String(repeating:"x",count:5992) + "\""] {
            XCTAssertThrowsError(try decision(bad))
        }
    }

    @MainActor func testSpeechEndpointProtectsOngoingSpeechWithoutDelayingQuietTurns() {
        let now = ContinuousClock.now
        func end(_ ms:Int?, continuous:Bool = true) -> Duration {
            now.duration(to:GlideSpeechInput.endpoint(change:now,voiced:ms.map {now.advanced(by:.milliseconds($0))},continuous:continuous))
        }
        XCTAssertEqual(end(nil),.milliseconds(850))
        XCTAssertEqual(end(100),.milliseconds(850))
        XCTAssertEqual(end(820),.milliseconds(1270))
        XCTAssertEqual(end(1250),.milliseconds(1300))
        XCTAssertEqual(end(1100,continuous:false),.milliseconds(1300))
    }

    func testInitialRouteRejectsIncompleteDeclarationsBeforeAdmission() throws {
        typealias Command = GlideEngineCommand
        func rejected(_ data:Data,_ reason:Command.RouteRejection) {
            XCTAssertThrowsError(try Command.initialRoute(data)) {XCTAssertEqual($0 as? Command.RouteRejection,reason)}
        }
        rejected(Data("{".utf8),.malformed)
        var fields:[String:Any] = ["aim":"blankDraft","command":"openKeySeries","summary":"",
                                   "steps":["escape a return"],"destination":"Source","window":""]
        func data() throws -> Data {try JSONSerialization.data(withJSONObject:fields)}
        rejected(try data(),.declaration)
        fields["checks"] = ["a","A"]
        rejected(try data(),.declaration)
        fields["checks"] = ["a","b"]
        rejected(try data(),.series)
        fields["steps"] = ["escape a return","escape b return"]
        let accepted = try Command.initialRoute(data())
        XCTAssertEqual(accepted.checks.pending,["a","b"])
        XCTAssertEqual(accepted.decision.operation,.open)
        fields["command"] = "open"
        rejected(try data(),.command)
    }

    func testGroupedActionsAndIndependentCheckpointOffsets() throws {
        func command(_ groups:[[String]]) throws -> GlideEngineCommand {
            let data = try JSONSerialization.data(withJSONObject:["aim":"desktopInput","checks":["a","b"],
                "command":"openKeySeries","destination":"Source","window":"","steps":groups,"summary":""] as [String:Any])
            return try GlideEngineCommand.initialRoute(data).command
        }
        let a = ["press escape","keys ab","press return"]
        let b = ["press escape","press b","press return"]
        let grouped = try command([a,b])
        XCTAssertEqual(try grouped.expandedGroups(),[["press escape","press a","press b","press return"],b])
        XCTAssertThrowsError(try command([a,Array(b.dropLast())]))
        XCTAssertThrowsError(try command([a,["press escape","press a","press b","press return"]]))
        XCTAssertThrowsError(try command([a,["press escape","press command+q","press return"]]))
        var session = GlideEngineSession(goal:"Check two views")
        var clock = GlideObservationClock()
        let target = UUID()
        let first = clock.observe(target:target)
        let turn = try session.submit(observation:"Window")
        let plan = GlideDecision(operation:.act,app:"Source",actions:["click A","click B","click C"])
        for stops in [[0],[4],[2,1],[1,1]] {
            XCTAssertThrowsError(try session.admitPlan(plan,for:turn,from:first,checkpoints:stops))
        }
        XCTAssertEqual(try session.admitPlan(plan,for:turn,from:first,checkpoints:[1,3]).actions,["click A"])
        XCTAssertTrue(session.endsCheckpoint)
        try session.report("Changed",for:turn,completedActions:1)
        let next = try session.submit(observation:"Updated")
        let tail = try session.admitNext(for:next,from:clock.observe(target:target),verifiedProgress:true)
        XCTAssertEqual(tail?.actions,["click B","click C"])
        XCTAssertTrue(session.endsCheckpoint)
    }

    @MainActor func testSeriesRequiresExplicitGroupsAndSeparateFreshReceipts() throws {
        func decode(_ steps:[String]) throws -> GlideEngineCommand {
            let data = try JSONSerialization.data(withJSONObject:["aim":"blankDraft","checks":["one","two"],
                "command":"openKeySeries","destination":"Source","window":"","steps":steps,"summary":""] as [String:Any])
            return try JSONDecoder().decode(GlideEngineCommand.self,from:data)
        }
        let first = "escape 12345678901 return"
        for bad in [[first],[first,first],[first,"escape 3= return"],[first,"keys 9"],
                    [first,"escape x return return"],[first,"escape " + String(repeating:"x",count:22) + " return"]] {
            XCTAssertThrowsError(try decode(bad).decision(initial:true))
        }
        let command = try decode([first,"escape 7+9 return"])
        XCTAssertThrowsError(try command.decision(initial:false))
        var session = GlideEngineSession(goal:"Compare")
        let start = try session.submit(observation:"start")
        let input = try XCTUnwrap(command.continuation(for:start))
        try session.admit(command.decision(initial:true),for:start)
        try session.report("selected",for:start)
        let id = UUID()
        var clock = GlideObservationClock()
        let frame = clock.observe(target:id)
        XCTAssertTrue(input.bind(after:start,to:frame))
        var turn = try session.submit(observation:"ready")
        let plan = try input.claim(in:session,for:turn,frame:frame,app:"Source",title:"")
        var batch = try session.admitPlan(plan,for:turn,from:frame,inspectAfterReturn:true)
        XCTAssertEqual(batch.actions.count,12)
        for (index,expected) in [["press return"],["press escape","press 7","press +","press 9","press return"]].enumerated() {
            try session.report("result-\(index)",for:turn,completedActions:batch.actions.count)
            turn = try session.submit(observation:"updated")
            let next = clock.observe(target:id)
            var stopped = session
            XCTAssertNil(try stopped.admitNext(for:turn,from:next,verifiedProgress:false))
            XCTAssertEqual(stopped.remainingActionCount,0)
            batch = try XCTUnwrap(session.admitNext(for:turn,from:next,verifiedProgress:true))
            XCTAssertEqual(batch.actions,expected)
        }
        try session.report("final",for:turn,completedActions:batch.actions.count)
        let final = try session.submit(observation:"final")
        let reports = try session.update(for:final,since:1)
        XCTAssertTrue(reports.contains("result-1") && reports.contains("final"))
    }

    @MainActor func testCompactCommandOnlyReleasesReplyThroughBoundWrite() throws {
        func decode(_ kind:String,_ steps:[String],_ summary:String = "") throws -> GlideEngineCommand {
            let data = try JSONSerialization.data(withJSONObject:["command":kind,"destination":"Editor",
                "window":"","steps":steps,"summary":summary] as [String:Any])
            return try JSONDecoder().decode(GlideEngineCommand.self,from:data)
        }
        var session = GlideEngineSession(goal:"Draft a line")
        let turn = try session.submit(observation:"Source")
        let command = try decode("draftAndFinish",["A line"],"Complete")
        let open = try command.decision(initial:false)
        XCTAssertEqual(open,GlideDecision(operation:.open,app:"Editor"))
        let input = try XCTUnwrap(command.continuation(for:turn))
        XCTAssertTrue(input.blank)
        XCTAssertEqual(input.reply,"Complete")
        XCTAssertThrowsError(try decode("draftAndFinish",["Text"]).decision(initial:false))
        XCTAssertThrowsError(try decode("openKeys",["press command+q"]).continuation(for:turn))
        for bad in [["keys "],["keys 1 2"],["keys "+String(repeating:"a",count:37)],
                    ["press return","keys 2"],["press command+q"],["press ;"]] {
            XCTAssertThrowsError(try decode("openKeys",bad).decision(initial:true))
        }
        XCTAssertNoThrow(try decode("openKeys",["press escape","keys 5*4","press return"]).decision(initial:true))
        for bad in [["press escape"],["keys 5*4="],["keys 5*4","press return"],
                    ["keys "+String(repeating:"a",count:36)]] {
            XCTAssertThrowsError(try decode("openKeysAndReturn",bad).continuation(for:turn))
        }
        XCTAssertThrowsError(try decode("draft",[" "]).decision(initial:true))
        XCTAssertThrowsError(try decode("act",[]).decision(initial:false))
        XCTAssertThrowsError(try decode("inspect",["press return"]).decision(initial:false))
        XCTAssertThrowsError(try decode("act",["press return"]).decision(initial:true))
        XCTAssertThrowsError(try decode("done",[],"Complete").decision(initial:true))
        XCTAssertNoThrow(try JSONSerialization.data(withJSONObject:GlideEngineCommand.schema(initial:false)))
        let keys = try decode("openKeysAndReturn",["press escape","keys 5*4"])
        let continuation = try XCTUnwrap(keys.continuation(for:turn))
        try session.admit(keys.decision(initial:true),for:turn)
        try session.report("opened",for:turn)
        var clock = GlideObservationClock()
        let frame = clock.observe(target:UUID())
        XCTAssertTrue(continuation.bind(after:turn,to:frame))
        let next = try session.submit(observation:"focused")
        let plan = try continuation.claim(in:session,for:next,frame:frame,app:"Editor",title:"")
        XCTAssertEqual(plan.actions,["press escape","press 5","press *","press 4","press return"])
    }

    func testOutcomeRequiresNativeEvidenceBeforeDone() throws {
        typealias Outcome = GlideEngineCommand.Outcome
        var session = GlideEngineSession(goal:"Use a source and draft a note")
        func eligible(_ outcome:Outcome, changed:Bool = false, draft:Bool = false) -> Bool {
            outcome.allowsDone(in:session,observedWindow:true,observedChange:changed,verifiedDraft:draft)
        }
        let declared = try JSONDecoder().decode(GlideEngineCommand.self,from:Data(
            #"{"aim":"blankDraft","command":"inspect","destination":"Source","steps":[],"summary":"","window":""}"#.utf8))
        XCTAssertEqual(declared.outcome,.draft)
        let read = try session.submit(observation:"Ready")
        try session.admit(.init(operation:.inspect,app:"Source"),for:read)
        try session.report("Observed",for:read)
        XCTAssertTrue(eligible(.observe))
        XCTAssertFalse(eligible(.input,changed:true))
        XCTAssertFalse(eligible(.draft,changed:true,draft:true))
        let input = try session.submit(observation:"Source")
        try session.admit(.init(operation:.act,app:"Source",actions:["press 5"]),for:input)
        try session.report("Delivered",for:input,completedActions:1)
        XCTAssertFalse(eligible(.input))
        XCTAssertTrue(eligible(.input,changed:true))
        XCTAssertFalse(eligible(.draft,changed:true,draft:true))
        let write = try session.submit(observation:"Empty")
        try session.admit(.init(operation:.act,app:"Editor",actions:["fill 1 text"]),for:write)
        try session.report("Delivered",for:write,completedActions:1)
        XCTAssertFalse(eligible(.draft,changed:true))
        XCTAssertTrue(eligible(.draft,changed:true,draft:true))
        for initial in [true,false] {
            let fields = try XCTUnwrap(GlideEngineCommand.schema(initial:initial,allowDone:false)["properties"] as? [String:Any])
            XCTAssertEqual(fields["aim"] != nil,initial)
            let command = try XCTUnwrap(fields["command"] as? [String:Any])
            let choices = try XCTUnwrap(command["enum"] as? [String])
            XCTAssertFalse(choices.contains("done"))
            XCTAssertTrue(choices.contains("blocked"))
        }
    }

    func testInterruptedLaunchDoesNotInheritPriorInputCounts() throws {
        var session = GlideEngineSession(goal:"Open editor")
        let turn = try session.submit(observation:"Start")
        try session.admit(.init(operation:.open,app:"Editor"),for:turn)
        let context = session.interruptionContext(completed:3,inputIssued:true)
        XCTAssertTrue(context.contains("Verify the active window"))
        XCTAssertFalse(context.contains("completed="))
    }

    func testInterruptedBatchPreservesEvidenceButCannotResume() throws {
        var session = GlideEngineSession(goal:"Edit")
        var clock = GlideObservationClock()
        let target = UUID()
        let turn = try session.submit(observation:"Start")
        let actions = Array(repeating:"press 1",count:12) + ["press 9"]
        _ = try session.admitPlan(.init(operation:.act,app:"Editor",actions:actions),
                                  for:turn,from:clock.observe(target:target))
        let context = session.interruptionContext(completed:3,inputIssued:true)
        XCTAssertTrue(context.contains("completed=3/12, input issued=yes"))
        XCTAssertTrue(context.contains("Discarded queued actions: 1"))
        XCTAssertFalse(context.contains("press"))
        XCTAssertTrue(session.interruptionContext(completed:nil,inputIssued:nil).contains("input issued=unknown"))
        XCTAssertTrue(session.receipts.isEmpty)
        session.stop()
        XCTAssertEqual(session.remainingActionCount,0)
        XCTAssertThrowsError(try session.report("late",for:turn,completedActions:12))
        XCTAssertThrowsError(try session.submit(observation:"stale"))
    }

    func testTerminalCorrectionCannotDispatchInput() throws {
        func decode(_ op:String, _ text:String) throws -> GlideDecision {
            let data = try JSONSerialization.data(withJSONObject:["operation":op,"message":text])
            return try JSONDecoder().decode(GlideContinuousLoop.TerminalReply.self,from:data).decision()
        }
        XCTAssertThrowsError(try decode("act","press return"))
        XCTAssertThrowsError(try decode("open","Editor"))
        XCTAssertThrowsError(try decode("done","   "))
        XCTAssertThrowsError(try decode("done",String(repeating:"x",count:1201)))
        XCTAssertEqual(try decode("blocked","Missing evidence").operation,.blocked)
        let reply = try decode("done"," Verified ")
        XCTAssertEqual(reply.message,"Verified")
        XCTAssertTrue(reply.actions.isEmpty)
    }

    func testPlanningFrameIsFreshSingleUseAndBoundToOneObservation() {
        var clock = GlideObservationClock()
        let target = UUID(), stamp = clock.observe(target:target)
        var time = ContinuousClock.now.advanced(by:.seconds(-1))
        var frame = GlidePlanningFrame()
        frame.register(stamp,captured:time)
        XCTAssertTrue(frame.take(stamp,captured:time,now:time.advanced(by:.milliseconds(250))))
        XCTAssertFalse(frame.take(stamp,captured:time,now:time))
        time = time.advanced(by:.milliseconds(1))
        frame.register(stamp,captured:time)
        XCTAssertFalse(frame.take(clock.observe(target:target),captured:time,now:time))
        XCTAssertFalse(frame.take(stamp,captured:time,now:time))
        time = time.advanced(by:.milliseconds(1))
        frame.register(stamp,captured:time)
        XCTAssertFalse(frame.take(stamp,captured:time,now:time.advanced(by:.milliseconds(251))))
        time = time.advanced(by:.milliseconds(1))
        frame.register(stamp,captured:time)
        frame.retire()
        XCTAssertFalse(frame.take(stamp,captured:time,now:time))
        let menu = clock.observe(target:target,overlay:.menu)
        time = time.advanced(by:.milliseconds(1))
        frame.register(menu,captured:time)
        XCTAssertFalse(frame.take(menu,captured:time,now:time))
    }

    func testCaptureRetirementRejectsLateEncodersWithoutReplacingNewerPixels() {
        var clock = GlideObservationClock()
        let stamp = clock.observe(target:UUID())
        var frame = GlidePlanningFrame()
        let original = frame.fence
        frame.retire()
        XCTAssertFalse(frame.register(stamp,captured:.now,under:original))
        let active = frame.fence, t = ContinuousClock.now.advanced(by:.milliseconds(-1))
        XCTAssertTrue(frame.register(stamp,captured:t,under:active))
        XCTAssertFalse(frame.register(stamp,captured:t.advanced(by:.milliseconds(-1)),under:active))
        XCTAssertTrue(frame.take(stamp,captured:t,now:t))
        XCTAssertFalse(frame.register(stamp,captured:t,under:frame.fence))
        XCTAssertFalse(frame.register(stamp,captured:.now,under:active))
        XCTAssertTrue(frame.register(stamp,captured:.now,under:frame.fence))
    }

    func testLaunchIntentRequiresConsistentCommands() throws {
        let schema = GlideContinuousLoop.plannedLaunchSchema
        let fields = try XCTUnwrap(schema["properties"] as? [String:Any])
        XCTAssertEqual(fields.keys.sorted(), schema["required"] as? [String])
        XCTAssertNotNil(fields["actionMode"])
        XCTAssertNotNil(fields["observeReason"])
        let later = try XCTUnwrap(GlideContinuousLoop.plannedCommandSchema["properties"] as? [String:Any])
        XCTAssertNotNil(later["actions"])
        XCTAssertNil(fields["actions"])
        XCTAssertNotNil(later["actionMode"])
        XCTAssertNotNil(later["observeReason"])
        func accepted(_ mode:String, _ reason:String, _ kinds:[String], _ op:GlideDecision.Operation = .open) throws -> Bool {
            let data = try JSONSerialization.data(withJSONObject:[
                "actionMode":mode, "observeReason":reason, "windowTarget":"focused", "onVerifiedWrite":"",
                "afterOpen":kinds.map {["kind":$0,"value":"a"]}])
            let intent = try JSONDecoder().decode(GlideContinuousLoop.LaunchIntent.self,from:data)
            let response = try JSONDecoder().decode(GlideContinuousLoop.TypedResponse.self,from:data)
            return intent.accepts(.init(operation:op,app:"Tool"),response:response)
        }
        XCTAssertTrue(try accepted("sequence","none",["press","keys"]))
        XCTAssertTrue(try accepted("write","none",["write"]))
        XCTAssertTrue(try accepted("observe","needsView",[]))
        XCTAssertTrue(try accepted("observe","notOpen",[],.inspect))
        XCTAssertFalse(try accepted("sequence","none",[]))
        XCTAssertFalse(try accepted("write","none",["write","press"]))
        XCTAssertFalse(try accepted("sequence","none",["write"]))
        XCTAssertFalse(try accepted("observe","noInput",["press"]))
        XCTAssertFalse(try accepted("observe","none",[]))
        XCTAssertFalse(try accepted("sequence","none",["keys"],.inspect))
    }

    func testLaunchHasOnlyOneInputChannel() throws {
        let schema = GlideContinuousLoop.launchSchema
        let fields = try XCTUnwrap(schema["properties"] as? [String:Any])
        XCTAssertNil(fields["actions"])
        XCTAssertNotNil(fields["afterOpen"])
        XCTAssertEqual(schema["required"] as? [String],fields.keys.sorted())
        func decode(_ op:String) throws -> GlideDecision {
            let data = try JSONSerialization.data(withJSONObject:["operation":op,"app":"Tool","window":"","message":""])
            return try JSONDecoder().decode(GlideContinuousLoop.Launch.self,from:data).decision()
        }
        XCTAssertEqual(try decode("open"),GlideDecision(operation:.open,app:"Tool"))
        XCTAssertThrowsError(try decode("act"))
    }

    @MainActor func testTypedContinuationNeverSplitsLiteralIntoCommands() async throws {
        var session = GlideEngineSession(goal:"Write")
        let turn = try session.submit(observation:"initial")
        func decode(_ steps:[[String:String]]) throws -> GlideCommandContinuation? {
            let data = try JSONSerialization.data(withJSONObject:["windowTarget":"focused","afterOpen":steps,"onVerifiedWrite":"OK"])
            return try JSONDecoder().decode(GlideContinuousLoop.TypedResponse.self,from:data).continuation(for:turn)
        }
        XCTAssertNoThrow(try JSONSerialization.data(withJSONObject:GlideContinuousLoop.typedSchema))
        XCTAssertNil(try decode([]))
        let write = ["kind":"write","value":"Hello; press return"]
        XCTAssertTrue(try XCTUnwrap(decode([write])).blank)
        XCTAssertThrowsError(try decode([write,["kind":"press","value":"return"]]))
        XCTAssertThrowsError(try decode([["kind":"press","value":"cmd+q"]]))
        XCTAssertThrowsError(try decode([["kind":"write","value":"x\npress return"]]))
        XCTAssertFalse(try XCTUnwrap(decode([["kind":"keys","value":"123"]])).blank)
    }

    @MainActor func testEditorRequirementFollowsOnlyCurrentAction() async throws {
        var session = GlideEngineSession(goal:"Use two apps")
        let turn = try session.submit(observation:"desktop")
        func command(_ actions:[String], _ target:String = "focused") throws -> GlideCommandContinuation {
            let data = try JSONSerialization.data(withJSONObject:["windowTarget":target,"afterOpen":actions])
            return try GlideCommandContinuation(turn:turn,response:JSONDecoder().decode(GlideContinuousLoop.Response.self,from:data))
        }
        XCTAssertFalse(try command(["press escape","keys 123","press return"]).blank)
        XCTAssertTrue(try command(["type hello"]).blank)
        XCTAssertFalse(try command(["type hello"],"exact").blank)
        XCTAssertTrue(try command(["keys abc"],"blankEditor").blank)
        let fields = try XCTUnwrap(GlideContinuousLoop.commandSchema["properties"] as? [String:Any])
        let selector = try XCTUnwrap(fields["windowTarget"] as? [String:Any])
        XCTAssertEqual(selector["enum"] as? [String],["focused","exact"])
    }

    @MainActor func testDestinationBoundContinuation() async throws {
        var session = GlideEngineSession(goal:"Use an editor")
        let open = try session.submit(observation:"desktop")
        try session.admit(.init(operation:.open,app:"Editor",window:"Draft"),for:open)
        try session.report("opened",for:open)
        let next = try session.submit(observation:"focused")
        var clock = GlideObservationClock()
        let frame = clock.observe(target:UUID())
        let changed = clock.observe(target:frame.target)
        func staged() -> GlideCommandContinuation {
            let command = GlideCommandContinuation(turn:open,actions:["keys abc"],blank:false,reply:nil)
            XCTAssertTrue(command.bind(after:open,to:frame))
            return command
        }
        // Even when the new window and frame match the executed open, a
        // continuation proposed for another destination must never migrate.
        for other in [GlideDecision(operation:.open,app:"Other",window:"Draft"),
                      GlideDecision(operation:.open,app:"Editor",window:"Other")] {
            let redirected = GlideCommandContinuation(turn:open,actions:["keys abc"],blank:false,reply:nil,opening:other)
            XCTAssertTrue(redirected.bind(after:open,to:frame))
            XCTAssertThrowsError(try redirected.claim(in:session,for:next,frame:frame,app:"Editor",title:"Draft"))
        }
        let valid = staged()
        let step = try valid.claim(in:session,for:next,frame:frame,app:"Editor",title:"Draft")
        XCTAssertEqual(step.actions.count,3)
        XCTAssertThrowsError(try valid.claim(in:session,for:next,frame:frame,app:"Editor",title:"Draft"))
        let stale = staged()
        XCTAssertThrowsError(try stale.claim(in:session,for:next,frame:changed,app:"Editor",title:"Draft"))
        XCTAssertThrowsError(try stale.claim(in:session,for:next,frame:frame,app:"Editor",title:"Draft"))
        XCTAssertThrowsError(try staged().claim(in:session,for:next,frame:frame,app:"Editor",title:"Other"))
        XCTAssertThrowsError(try staged().claim(in:session,for:next,frame:frame,app:"Other",title:"Draft"))
        XCTAssertThrowsError(try staged().claim(in:session,for:open,frame:frame,app:"Editor",title:"Draft"))
        XCTAssertFalse(staged().bind(after:open,to:changed))
        let modal = clock.observe(target:frame.target,overlay:.sheet)
        XCTAssertThrowsError(try staged().claim(in:session,for:next,frame:modal,app:"Editor",title:"Draft"))
    }

    func testWindowTargetSeparatesBlankFromNamedDocuments() throws {
        typealias Target = GlideContinuousLoop.WindowTarget
        let unnamed = GlideDecision(operation:.open, app:"Editor")
        let named = GlideDecision(operation:.open, app:"Editor", window:"Draft 2")
        XCTAssertTrue(Target.blankEditor.accepts(unnamed))
        XCTAssertFalse(Target.blankEditor.accepts(named))
        XCTAssertFalse(Target.blankEditor.accepts(.init(operation:.act)))
        XCTAssertFalse(Target.focused.accepts(named))
        XCTAssertFalse(Target.exact.accepts(unnamed))
        XCTAssertTrue(Target.exact.accepts(named))
        XCTAssertTrue(try XCTUnwrap(GlideContinuousLoop.targetedSchema["required"] as? [String]).contains("windowTarget"))
    }

    func testChainUsesNewInputOnlyAfterCompletion() throws {
        let full = Data(#"{"input":[{"role":"user","content":"goal"}],"stream":true,"store":false}"#.utf8)
        let next = Data(#"[{"role":"user","content":"receipt"}]"#.utf8)
        for id in [nil,"response-1"] as [String?] {
            let text = try GlideContinuousLoop.create(full,previous:id,input:next)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with:Data(text.utf8)) as? [String:Any])
            XCTAssertEqual(object["type"] as? String,"response.create")
            XCTAssertNil(object["stream"])
            XCTAssertEqual(object["store"] as? Bool,false)
            XCTAssertEqual(object["previous_response_id"] as? String,id)
            let input = try XCTUnwrap(object["input"] as? [[String:String]])
            XCTAssertEqual(input.first?["content"],id == nil ? "goal" : "receipt")
        }
        XCTAssertThrowsError(try GlideContinuousLoop.create(full,previous:"r",input:Data("[]".utf8)))
    }

    func testDeliverySummaryFollowsCursorAndNeverLogsPayloads() throws {
        var session = GlideEngineSession(goal:"private goal")
        let target = UUID()
        var clock = GlideObservationClock()
        let first = try session.submit(observation:"frame")
        let keys = Array(repeating:"press x",count:12) + ["press y","press return"]
        _ = try session.admitPlan(.init(operation:.act,app:"Private",actions:keys),
                                  for:first,from:clock.observe(target:target))
        try session.report("private receipt",for:first,completedActions:12)
        let next = try session.submit(observation:"next")
        _ = try session.admitNext(for:next,from:clock.observe(target:target),verifiedProgress:true)
        try session.report("second",for:next,completedActions:2)
        let last = try session.submit(observation:"after")
        let report = try XCTUnwrap(session.delivery(since:0))
        XCTAssertEqual(report.summary,"Input receipts #0-#1 batches=2 delivered=14/14 last=returnKey")
        var checks = try GlideEngineCommand.SourceChecks(["first","second"])
        checks.observe(report,changed:true)
        checks.observe(report,changed:true)
        XCTAssertEqual(checks.pending,["second"])
        XCTAssertTrue(try session.update(for:last,since:0).contains(report.summary))
        XCTAssertEqual(try session.delivery(since:1)?.completed,2)
        XCTAssertNil(try session.delivery(since:2))
        XCTAssertThrowsError(try session.delivery(since:-1))
        try session.admit(.init(operation:.act,app:"Editor",actions:["type private"]),for:last)
        try session.report("uncertain",for:last,issued:true)
        let unknown = try XCTUnwrap(session.delivery(since:2))
        XCTAssertNil(unknown.completed)
        XCTAssertEqual(unknown.ending,.unknown)
        checks.observe(unknown,changed:true)
        XCTAssertEqual(checks.pending,["second"])
        XCTAssertFalse(unknown.summary.contains("private"))
    }

    func testPendingChecksRestrictCompletionAndRetireUnchangedReceipts() throws {
        XCTAssertThrowsError(try GlideEngineCommand.SourceChecks(["A"," a "]))
        var checks = try GlideEngineCommand.SourceChecks(["left","right"])
        let first = GlideEngineSession.Delivery(first:1,last:2,batches:2,completed:2,admitted:2,ending:.press)
        checks.observe(first,changed:false)
        checks.observe(first,changed:true)
        XCTAssertEqual(checks.pending.count,2)
        for index:UInt64 in [3,4] {
            let pending = !checks.pending.isEmpty
            let schema = GlideEngineCommand.schema(initial:false,allowDone:true,pendingChecks:pending)
            let fields = try XCTUnwrap(schema["properties"] as? [String:Any])
            let command = try XCTUnwrap(fields["command"] as? [String:Any])
            let choices = try XCTUnwrap(command["enum"] as? [String])
            XCTAssertFalse(choices.contains("draftAndFinish") || choices.contains("draft") || choices.contains("done"))
            XCTAssertTrue(choices.contains("blocked") && choices.contains("act"))
            checks.observe(.init(first:index,last:index,batches:1,completed:1,admitted:1,ending:.click),changed:true)
        }
        XCTAssertTrue(checks.pending.isEmpty)
    }

    func testReportCursorIncludesEveryLocalReceipt() throws {
        var session = GlideEngineSession(goal:"private goal")
        for index in 0..<7 {
            let turn = try session.submit(observation:"frame")
            try session.admit(.init(operation:.inspect,app:"Current"),for:turn)
            try session.report("report-\(index)",for:turn)
            XCTAssertThrowsError(try session.update(for:turn,since:0))
        }
        let turn = try session.submit(observation:"fresh frame")
        let update = try session.update(for:turn,since:1)
        XCTAssertTrue(update.contains("fresh frame"))
        XCTAssertFalse(update.contains("private goal"))
        XCTAssertFalse(update.contains("report-0"))
        for index in 1..<7 { XCTAssertTrue(update.contains("report-\(index)")) }
        XCTAssertThrowsError(try session.update(for:turn,since:8))
    }

    @MainActor func testFullReplacementRequiresEveryIssuedCommand() async throws {
        var session = GlideEngineSession(goal:"Replace document")
        let turn = try session.submit(observation:"Occupied")
        let write = GlideDecision(operation:.act,app:"Editor",actions:["press command+a","type \"Title\nBody\""])
        try session.admit(write,for:turn)
        let reply = try XCTUnwrap(GlideContinuousLoop.WriteReply(turn:turn,decision:write,reply:"Reviewed"))
        XCTAssertNil(try reply.reportIfVerified(in:&session,for:turn,result:"No delivery",verified:true))
        let missing = GlideCommandBatch(count:2)
        try await missing.perform([0,1]) {i,attempt in if i == 0 {attempt.markIssued()}}
        XCTAssertNil(reply.confirming([missing]))
        let delivered = GlideCommandBatch(count:2)
        try await delivered.perform([0,1]) {_,attempt in attempt.markIssued()}
        let confirmed = try XCTUnwrap(reply.confirming([delivered]))
        XCTAssertNil(try confirmed.reportIfVerified(in:&session,for:turn,result:"Mismatch",verified:false))
        XCTAssertTrue(session.receipts.isEmpty)
        XCTAssertEqual(try confirmed.reportIfVerified(in:&session,for:turn,result:"Read back",verified:true),"Reviewed")
        XCTAssertEqual(session.receipts.last?.completed,2)
        XCTAssertNil(GlideContinuousLoop.WriteReply(turn:turn,decision:.init(operation:.act,app:"Editor",
            actions:["press return","type \"Body\""]),reply:"Done"))
    }

    func testWriteReplyRequiresVerifiedMatchingReceipt() throws {
        var session = GlideEngineSession(goal:"Draft a line")
        let turn = try session.submit(observation:"Empty")
        let write = GlideDecision(operation:.act,app:"Editor",actions:["fill 1 hello"])
        let reply = try XCTUnwrap(GlideContinuousLoop.WriteReply(turn:turn,decision:write,reply:"Done"))
        XCTAssertNil(GlideContinuousLoop.WriteReply(turn:turn,decision:.init(operation:.act,app:"Editor",actions:["press return"]),reply:"Done"))
        XCTAssertNil(reply.resolve(in:session,verified:true))
        try session.admit(write,for:turn)
        var staged = session
        XCTAssertNil(try reply.reportIfVerified(in:&staged,for:turn,result:"Pending",verified:false))
        XCTAssertTrue(staged.receipts.isEmpty)
        XCTAssertEqual(try reply.reportIfVerified(in:&staged,for:turn,result:"Read back",verified:true),"Done")
        XCTAssertEqual(staged.receipts.count,1)
        var other = GlideEngineSession(goal:"Other")
        let unrelated = try other.submit(observation:"Empty")
        XCTAssertNil(try reply.reportIfVerified(in:&other,for:unrelated,result:"Wrong turn",verified:true))
        XCTAssertTrue(other.receipts.isEmpty)
        var failed = session
        try failed.report("Rejected",for:turn,completedActions:0)
        XCTAssertNil(reply.resolve(in:failed,verified:true))
        try session.report("Issued",for:turn,completedActions:1)
        XCTAssertNil(reply.resolve(in:session,verified:false))
        XCTAssertEqual(reply.resolve(in:session,verified:true),"Done")
        let next = try session.submit(observation:"Observed")
        try session.admit(.init(operation:.inspect,app:"Editor"),for:next)
        try session.report("Changed",for:next)
        XCTAssertNil(reply.resolve(in:session,verified:true))
    }

    func testStreamProgressDeadlineCannotReopenOrOutliveTheAttempt() {
        let start = ContinuousClock.now
        func time(_ seconds:Int) -> ContinuousClock.Instant {start.advanced(by:.seconds(seconds))}
        var deadline = GlideContinuousLoop.Deadline(now:start,timeout:.seconds(18),
            progress:.init(first:.seconds(12),idle:.seconds(6)))
        XCTAssertEqual(deadline.next,time(12))
        deadline.receivedText(at:time(1))
        XCTAssertEqual(deadline.next,time(7))
        deadline.receivedText(at:time(6))
        XCTAssertEqual(deadline.next,time(12))
        deadline.receivedText(at:time(12))
        XCTAssertEqual(deadline.next,time(12))
        var retry = GlideContinuousLoop.Deadline(now:start,timeout:.seconds(18),
            progress:.init(first:.seconds(12),idle:.seconds(6)))
        XCTAssertNotEqual(retry.id,deadline.id)
        retry.receivedText(at:time(11))
        retry.receivedText(at:time(16))
        XCTAssertEqual(retry.next,time(18))
        var opening = GlideContinuousLoop.Deadline(now:start,timeout:.seconds(18),
            progress:.init(first:.seconds(12),idle:.seconds(6),generation:.seconds(6)))
        opening.receivedText(at:time(1))
        for t in 2...8 {
            opening.receivedText(at:time(t))
            XCTAssertEqual(opening.next,time(7))
        }
        var standard = GlideContinuousLoop.Deadline(now:start,timeout:.seconds(40),progress:nil)
        standard.receivedText(at:time(1))
        XCTAssertEqual(standard.next,time(40))
    }

    func testStopIsTerminal() async throws {
        let loop = GlideContinuousLoop()
        await loop.stop()
        do {
            _ = try await loop.exchange(session:.shared,request:URLRequest(url:URL(string:"wss://invalid.invalid")!),
                body:Data(),incrementalInput:Data()) { _ in }
            XCTFail()
        } catch GlideContinuousLoop.Failure.closed {}
    }
}

extension ContinuousLoopTests {
    func testPreviewAcrossEverySplit() {
        let prefix = #"{"checks":[{"destination":"wrong","command":"open"}],"command":"open","destination":"A\"B,}", "steps":["#
        for split in prefix.indices {
            var hint = GlideDestinationPreview()
            let parts = [String(prefix[..<split]), String(prefix[split...]), prefix]
            XCTAssertEqual(parts.compactMap { hint.append($0) }, [#"A"B,}"#])
        }
    }

    func testPreviewSkipsIncompleteAndNonTargetCommands() {
        for raw in [#"{"command":"open","destination":"Editor"#,
                    #"{"command":"act","destination":"Editor"}"#,
                    #"{"command":"blocked","destination":"Editor"}"#,
                    #"{"command":"inspect","destination":"a/b"}"#,
                    #"{"summary":"\"destination\":\"fake\"","command":"open"}"#] {
            var hint = GlideDestinationPreview()
            XCTAssertNil(hint.append(raw))
        }
    }
}

extension ContinuousLoopTests {
    func testUnconnectedAndRetiredLoopsHaveNoSteeringIdentity() async {
        let loop = GlideContinuousLoop()
        let before = await loop.beginRevision()
        XCTAssertNil(before)
        await loop.stop()
        let after = await loop.beginRevision()
        XCTAssertNil(after)
    }
}

extension ContinuousLoopTests {
    func testPreparationRejectsBodiesAndMismatchedRequestIdentity() async throws {
        let loop = GlideContinuousLoop()
        var request = URLRequest(url:URL(string:"wss://example.invalid/stream")!)
        request.setValue("session-a",forHTTPHeaderField:"Authorization")
        XCTAssertTrue(GlideContinuousLoop.matchesUpgrade(request,request))
        var different = request
        different.setValue("session-b",forHTTPHeaderField:"Authorization")
        XCTAssertFalse(GlideContinuousLoop.matchesUpgrade(request,different))
        different = request
        different.url = URL(string:"wss://example.invalid/other")
        XCTAssertFalse(GlideContinuousLoop.matchesUpgrade(request,different))
        different = request
        different.httpBody = Data([1])
        XCTAssertFalse(GlideContinuousLoop.matchesUpgrade(request,different))
        do {
            try await loop.prepare(session:.shared,request:different)
            XCTFail("A warm-up cannot contain input.")
        } catch GlideContinuousLoop.Failure.invalidEvent {}
        await loop.stop()
        do {
            try await loop.prepare(session:.shared,request:request)
            XCTFail("Closed loop accepted preparation")
        } catch GlideContinuousLoop.Failure.closed {}
    }
}

extension ContinuousLoopTests {
    func testLineBoundariesAreExplicitAndLiteralBackslashesSurvive() throws {
        func actions(_ step:Any) throws -> [String] {
            let data = try JSONSerialization.data(withJSONObject:["command":"act","destination":"Editor",
                "window":"","steps":["press command+a",step] as [Any],"summary":""] as [String:Any])
            return try JSONDecoder().decode(GlideEngineCommand.self,from:data).decision(initial:false).actions
        }
        XCTAssertEqual(try actions(["lines":["Heading","","Body"]]).last,"type \"Heading\n\nBody\"")
        XCTAssertEqual(try actions(["lines":[#"C:\new"#]]).last,"type \"C:\\new\"")
        XCTAssertThrowsError(try actions(#"type "Heading\nBody""#))
        XCTAssertThrowsError(try actions(["lines":["Heading\nBody"]]))
        XCTAssertThrowsError(try actions(["lines":[] as [String]]))
    }
}

extension ContinuousLoopTests {
    func testSeriesRetryRequiresFlatActionsAndStillDeclaresChecks() throws {
        let schema = GlideEngineCommand.schema(initial:true,allowDone:false,sourceChecks:true,recovering:.series)
        let fields = try XCTUnwrap(schema["properties"] as? [String:Any])
        let kinds = try XCTUnwrap((fields["command"] as? [String:Any])?["enum"] as? [String])
        XCTAssertFalse(kinds.contains("openKeySeries"))
        XCTAssertTrue(kinds.contains("openKeysAndReturn"))
        XCTAssertTrue((schema["required"] as? [String])?.contains("checks") == true)
        let items = (fields["steps"] as? [String:Any])?["items"] as? [String:String]
        XCTAssertEqual(items?["type"],"string")
    }

    func testSingleExplicitGroupStillRequiresMatchingCheckAndFinalKey() throws {
        func route(_ checks:[String],_ steps:[String]) throws -> GlideEngineCommand {
            let data = try JSONSerialization.data(withJSONObject:["aim":"desktopInput","checks":checks,
                "command":"openKeySeries","destination":"Source","window":"","steps":[steps],"summary":""] as [String:Any])
            return try GlideEngineCommand.initialRoute(data).command
        }
        let keys = ["press escape","keys a","press return"]
        XCTAssertEqual(try route(["one"],keys).expandedGroups(),[["press escape","press a","press return"]])
        XCTAssertThrowsError(try route([],keys))
        XCTAssertThrowsError(try route(["one","two"],keys))
        XCTAssertThrowsError(try route(["one"],Array(keys.dropLast())))
    }
}
