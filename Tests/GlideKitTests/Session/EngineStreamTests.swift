@_spi(Execution) import GlideHarness
import XCTest
@testable import GlideCore

final class EngineStreamTests:XCTestCase {
    func testSelectionFinishIsExplicitAndLimitedToOneInput() throws {
        typealias Finish = GlideEngineCommand.FinishWhen
        let base = GlideEngineCommand.schema(initial:false)
        let extended = Finish.adding(to:base)
        XCTAssertFalse((base["required"] as? [String])?.contains("finishWhen") == true)
        XCTAssertTrue((extended["required"] as? [String])?.contains("finishWhen") == true)
        let drag = GlideDecision(operation:.act,app:"Editor",actions:["drag 3,10 to 50,10"])
        let goal = Finish.allTextSelectedUnchanged
        XCTAssertTrue(goal.permitsSelection(drag,outcome:.input,pendingChecks:false))
        XCTAssertFalse(Finish.keepWorking.permitsSelection(drag,outcome:.input,pendingChecks:false))
        XCTAssertFalse(goal.permitsSelection(drag,outcome:.draft,pendingChecks:false))
        XCTAssertFalse(goal.permitsSelection(drag,outcome:.input,pendingChecks:true))
        for actions in [["press command+a"],["drag 3,10 to 50,10","press return"],[]] {
            XCTAssertFalse(goal.permitsSelection(.init(operation:.act,app:"Editor",actions:actions),outcome:.input,pendingChecks:false))
        }
        let plain = #"{"command":"act","steps":["drag 3,10 to 50,10"],"summary":"","window":"","destination":"Editor"}"#
        let decoder = JSONDecoder()
        XCTAssertNil(try decoder.decode(GlideEngineCommand.self,from:Data(plain.utf8)).finishWhen)
        let json = plain.dropLast() + #","finishWhen":"allTextSelectedUnchanged"}"#
        XCTAssertEqual(try decoder.decode(GlideEngineCommand.self,from:Data(json.utf8)).finishWhen,goal)
    }

    @MainActor func testInspectionDuringGenerationCannotOutliveSteering() async throws {
        var phases = [UUID:[GlideDeliveryTimeline.Inspection]]()
        var retired = Set<UUID>()
        let link = try GlideProviderSession<String,Int>(instruction:"read") { input in
            switch input {
            case .inspection(_,let id,let phase): phases[id,default:[]].append(phase)
            case .retired(let revision): retired.insert(revision)
            default: break
            }
        }
        defer {link.stop()}
        let frame = try link.observe("source",captured:.now)
        let update = try link.begin(on:frame)
        let first = UUID(), second = UUID()
        try update.append("header")
        let value = try await update.inspect(id:first) { 42 }
        XCTAssertEqual(value,42)
        var gate:CheckedContinuation<Void,Never>?
        let read = Task { @MainActor in
            try await update.inspect(id:second) {
                await withCheckedContinuation {gate = $0}
                return 99
            }
        }
        while gate == nil {await Task.yield()}
        try update.append("payload")
        try link.steer("correction")
        gate?.resume()
        do {_ = try await read.value; XCTFail("Retired inspection escaped")} catch {}
        let deadline = ContinuousClock.now.advanced(by:.seconds(1))
        while !retired.contains(update.revision), ContinuousClock.now < deadline {await Task.yield()}
        XCTAssertTrue(retired.contains(update.revision))
        XCTAssertEqual(phases[first],[.started,.succeeded])
        XCTAssertEqual(phases[second],[.started,.retired])
        do {_ = try await update.inspect { 0 }; XCTFail("Read admitted on old revision")} catch {}
    }

    @MainActor func testIndependentTypedSubmissionsAndStreamingFeedback() async throws {
        var values = [Int]()
        var completed = [UUID]()
        let link = try GlideProviderSession<String,Int>(instruction:"first") { input in
            if case .delivery(_, .result(let result)) = input {completed.append(result.id)}
        }
        defer {link.stop()}
        let frame = try link.observe("source",captured:.now)
        let a = try link.begin(on:frame)
        let b = try link.begin(on:frame)
        try a.append("one")
        try b.append("two")
        XCTAssertTrue(values.isEmpty)
        var gate:CheckedContinuation<Void,Never>?
        let first = try a.submit(7) { value,_,_ in
            values.append(value)
            await withCheckedContinuation {gate = $0}
        }
        while gate == nil {await Task.yield()}
        try b.append(" more")
        let second = try b.submit(8) { value,_,_ in values.append(value) }
        XCTAssertEqual(b.deltaBytes,8)
        XCTAssertThrowsError(try b.append("late"))
        let (fresh,_) = try await link.deliver("mid-flight",captured:.now)
        XCTAssertEqual(values,[7])
        XCTAssertTrue(completed.isEmpty)
        gate?.resume()
        _ = try await second.value()
        _ = try await first.value()
        XCTAssertEqual(values,[7,8])
        XCTAssertEqual(completed,[first.id,second.id])
        let stale = try link.begin(on:fresh)
        try link.steer("revision")
        XCTAssertThrowsError(try stale.submit(9) {_,_,_ in XCTFail("stale")})
    }

    @MainActor func testPartialNativeFailureRequiresFreshFrameAndKnownDelivery() async throws {
        enum Failure:Error {case fieldNotFocused}
        for ambiguous in [false,true] {
            var parentResult:GlideCommandResult?
            let session = try GlideAgentSession<Int>(instruction:"navigate") { event in
                if case .delivery(_, .result(let result)) = event {parentResult = result}
            }
            defer {session.stop()}
            let frame = try session.observe(1,captured:.now)
            let native = GlideExecutionRuntime()
            let batch = GlideCommandBatch(count:3)
            do {
                try await session.execute(on:frame) {parent,ticket in
                    try await native.execute([batch],ticket:ticket,onEvent:session.nativeReporter(for:parent)) { _ in
                        try batch.finish(batch.ids[0],status:.succeeded,issued:true,start:.now,elapsed:.zero)
                        try batch.finish(batch.ids[1],status:.failed,issued:ambiguous,start:.now,elapsed:.zero)
                        throw Failure.fieldNotFocused
                    }
                }
                XCTFail("Expected failure")
            } catch Failure.fieldNotFocused {}
            XCTAssertEqual(parentResult?.status,.failed)
            XCTAssertEqual(parentResult?.inputIssued,true)
            XCTAssertThrowsError(try session.begin(on:frame))
            if ambiguous {
                XCTAssertThrowsError(try session.observe(2,captured:.now))
            } else {
                let fresh = try session.observe(2,captured:.now)
                let result = try await session.execute(on:fresh) {_,_ in }
                XCTAssertEqual(result.status,.succeeded)
            }
        }
    }

    @MainActor func testNativeReceiptsPrecedeParentAndSurviveSteering() async throws {
        var order = [String]()
        var revisions = Set<UUID>()
        var parents = Set<UUID>()
        let session = try GlideAgentSession<Int>(instruction:"start") { event in
            switch event {
            case .nativeDelivery(let revision,let parent,.result(let result)):
                revisions.insert(revision)
                parents.insert(parent)
                order.append(result.status.rawValue)
            case .delivery(_, .result(let result)):
                XCTAssertTrue(parents.contains(result.id))
                XCTAssertTrue(result.inputIssued)
                order.append("parent")
            default:break
            }
        }
        defer {session.stop()}
        let original = session.revision
        let frame = try session.observe(1,captured:.now)
        let native = GlideExecutionRuntime()
        let batch = GlideCommandBatch(count:2)
        do {
            try await session.execute(on:frame) {parent,ticket in
                try await native.execute([batch],ticket:ticket,onEvent:session.nativeReporter(for:parent)) { _ in
                    try batch.finish(batch.ids[0],status:.succeeded,issued:true,start:.now,elapsed:.zero)
                    _ = try await session.deliver(2,captured:.now)
                    XCTAssertEqual(order,["succeeded"])
                    try session.steer("change")
                    try ticket.check()
                }
            }
            XCTFail("superseded decision succeeded")
        } catch is CancellationError {}
        XCTAssertEqual(order,["succeeded","skipped","parent"])
        XCTAssertEqual(revisions,[original])
    }

    @MainActor func testAgentSessionCorrectionWhileDispatching() async throws {
        var results = [GlideCommandResult]()
        var observations = [String]()
        let session = try GlideAgentSession<String>(instruction:"initial") { input in
            switch input {
            case .delivery(_, .result(let result)): results.append(result)
            case .observation(_,_,let sample,_): observations.append(sample)
            default: break
            }
        }
        defer {session.stop()}
        let (frame,original) = try await session.deliver("source",captured:.now)
        XCTAssertEqual(original,"source")
        var gate:CheckedContinuation<Void,Never>?
        let prior = Task { @MainActor in
            try await session.execute(on:frame) {_,ticket in
                await withCheckedContinuation {gate = $0}
                try ticket.check()
            }
        }
        while gate == nil {await Task.yield()}
        _ = try await session.deliver("during execution",captured:.now)
        try session.beginSpeech()
        gate?.resume()
        do {_ = try await prior.value;XCTFail("superseded input succeeded")} catch {}
        try session.commitSpeech("correction")
        let (replacement,_) = try await session.deliver("new source",captured:.now)
        do {
            try await session.execute(on:frame) {_,_ in XCTFail("stale frame ran")}
            XCTFail("accepted stale frame")
        } catch {}
        let final = try await session.execute(on:replacement) {attempt,ticket in
            try ticket.check()
            attempt.markIssued()
        }
        XCTAssertTrue(final.inputIssued)
        XCTAssertEqual(results.map { $0.inputIssued },[false,true])
        XCTAssertEqual(observations,["source","during execution","new source"])
    }

    typealias Stream = GlideEngineStream<Int,String>
    @MainActor func testFramesAndPacketsOverlapWithOrderedReceipts() async throws {
        let runtime = GlideExecutionRuntime()
        var receipts = [GlideCommandResult]()
        var frames = [GlideDeliveryTimeline.Frame]()
        var seen = [Stream.FrameID]()
        var gate:CheckedContinuation<Void,Never>?
        let link = Stream(runtime:runtime,send:{event in
            switch event {
            case .observation(let frame): frames.append(frame.timing)
            case .command(.result(let result)): receipts.append(result)
            default:break
            }
        },dispatch:{frame,command,attempt,ticket in
            seen.append(frame)
            if command == "first" {await withCheckedContinuation {gate = $0}}
            try ticket.post {attempt.markIssued()}
        })
        let first = try link.publish(1,captured:.now)
        let ids = try link.enqueue(["first"],sequence:0,frame:first)
        while gate == nil {await Task.yield()}
        let second = try await runtime.observe {try link.publish(2,captured:.now)}
        XCTAssertThrowsError(try link.enqueue(["duplicate"],sequence:0,frame:first))
        let next = try link.enqueue(["second","third"],sequence:1,frame:first)
        XCTAssertEqual(frames.last?.pending,1)
        XCTAssertTrue(receipts.isEmpty)
        gate?.resume()
        await link.flush()
        XCTAssertEqual(seen,[first,first,first])
        XCTAssertEqual(receipts.map(\.id),ids+next)
        XCTAssertThrowsError(try link.publish(3,captured:first.captured))
        try link.publish(4,captured:.now)
        XCTAssertEqual(frames.last?.issuedBeforeCapture,3)
        XCTAssertEqual(frames.last?.pending,0)
        let other = Stream(runtime:GlideExecutionRuntime(),send:{_ in},dispatch:{_,_,_,_ in XCTFail()})
        XCTAssertThrowsError(try other.enqueue(["stale"],sequence:0,frame:second))
    }

    @MainActor func testStopAccountsForActiveAndQueuedCommands() async throws {
        var receipts = [GlideCommandResult]()
        var ended = false
        var gate:CheckedContinuation<Void,Never>?
        let link = Stream(runtime:GlideExecutionRuntime(),send:{event in
            if case .command(.result(let receipt)) = event {receipts.append(receipt)}
            if case .stopped = event {ended = true}
        },dispatch:{_,command,attempt,ticket in
            XCTAssertEqual(command,"active")
            try ticket.post {attempt.markIssued()}
            await withCheckedContinuation {gate = $0}
            try ticket.check()
        })
        let frame = try link.publish(0,captured:.now)
        let ids = try link.enqueue(["active","skip"],sequence:0,frame:frame)
        while gate == nil {await Task.yield()}
        let queued = try link.enqueue(["later"],sequence:1,frame:frame)
        link.interrupt()
        gate?.resume()
        await link.flush()
        XCTAssertTrue(ended)
        XCTAssertEqual(receipts.map(\.id),ids+queued)
        XCTAssertEqual(receipts.map(\.status),[.interrupted,.skipped,.skipped])
        XCTAssertEqual(receipts.map(\.inputIssued),[true,false,false])
        XCTAssertThrowsError(try link.publish(1,captured:.now))
    }
}

extension EngineStreamTests {
    @MainActor func testSpeechRetiresInputButKeepsConnectionAndReceipts() async throws {
        typealias Channel = GlideInferenceChannel<Int,String>
        let barrier = GlideInterruption()
        var gate:CheckedContinuation<Void,Never>?
        var issued = [String]()
        let channel = Channel(runtime:GlideExecutionRuntime(interruption:barrier)) { _,command,attempt,ticket in
            try ticket.post {issued.append(command); attempt.markIssued()}
            if command == "active" {
                await withCheckedContinuation {gate = $0}
                try ticket.check()
            }
        }
        func packet(_ commands:[String]) -> Channel.Generation.Batch {
            let id = UUID()
            return .init(batch:0,updates:[.init(id:id,op:.begin),.init(id:id,op:.ready,command:commands)])
        }
        let old = channel.revision
        let first = try channel.observe(1,captured:.now,revision:old)
        let ids = try channel.receive(packet(["active","obsolete"]),for:first,revision:old)
        while gate == nil {await Task.yield()}
        try channel.audio(Data([1]),captured:.now,revision:old)
        let more = try channel.receive(packet(["queued"]),for:first,revision:old)
        barrier.interrupt()
        let new = try channel.beginSpeech()
        XCTAssertThrowsError(try channel.observe(2,captured:first.captured,revision:new))
        XCTAssertThrowsError(try channel.receive(packet(["late"]),for:first,revision:old))
        let next = try channel.observe(3,captured:.now,revision:new)
        try channel.audio(Data([2]),captured:.now,revision:new)
        XCTAssertThrowsError(try channel.receive(packet(["premature"]),for:next,revision:new))
        XCTAssertThrowsError(try channel.commitSpeech("late",revision:old))
        try channel.commitSpeech("correction",revision:new)
        let corrected = packet(["corrected"])
        let last = try channel.receive(corrected,for:next,revision:new)
        XCTAssertThrowsError(try channel.receive(corrected,for:next,revision:new))
        gate?.resume()
        await channel.flush()
        XCTAssertEqual(issued,["active","corrected"])
        _ = try channel.observe(4,captured:.now,revision:new)
        var receipts = [UUID]()
        var audio = [Data]()
        var seen = [Int]()
        for await event in channel.inputs {
            switch event {
            case .audio(_,_,let data): audio.append(data)
            case .delivery(_, .result(let receipt)): receipts.append(receipt.id)
            case .observation(_,_,let value,let timing):
                seen.append(value)
                if value == 4 {
                    XCTAssertEqual(timing.issuedBeforeCapture,2)
                    XCTAssertEqual(timing.pending,0)
                    channel.stop()
                }
            default:break
            }
        }
        XCTAssertEqual(Set(receipts),Set(ids+more+last))
        XCTAssertEqual(receipts.count,4)
        XCTAssertEqual(seen,[3,4])
        XCTAssertEqual(audio,[Data([2])])
    }
}

extension EngineStreamTests {
    @MainActor func testIndependentGenerationAndFrameBinding() async throws {
        typealias Channel = GlideInferenceChannel<Int,String>
        var issued = [String]()
        let channel = Channel(runtime:GlideExecutionRuntime()) { _,command,attempt,ticket in
            try ticket.post {issued.append(command);attempt.markIssued()}
        }
        let revision = try channel.steer("start")
        let first = try channel.observe(1,captured:.now,revision:revision)
        let a = UUID(), b = UUID()
        try channel.receive(.init(batch:0,updates:[.init(id:a,op:.begin),.init(id:a,op:.delta,append:"part")]),
                            for:first,revision:revision)
        let next = try channel.observe(2,captured:.now,revision:revision)
        let late = Channel.Generation.Batch(batch:1,updates:[.init(id:a,op:.ready,command:["wrong"])])
        XCTAssertThrowsError(try channel.receive(late,for:next,revision:revision))
        try channel.receive(.init(batch:0,updates:[.init(id:b,op:.begin),.init(id:b,op:.ready,command:["independent"])]),
                            for:next,revision:revision)
        await channel.flush()
        XCTAssertEqual(issued,["independent"])
        try channel.receive(.init(batch:1,updates:[.init(id:a,op:.cancelled)]),for:first,revision:revision)
        XCTAssertThrowsError(try channel.receive(late,for:first,revision:revision))
        channel.stop()
    }
}

extension EngineStreamTests {
    @MainActor func testWatchRetiresLateCompletion() async throws {
        let watch = GlideInferenceWatch()
        do {
            _ = try await watch.run {
                watch.observe(changed:true,after:.zero) {true}
                try? await Task.sleep(for:.seconds(1))
                return 1
            }
            XCTFail("Late completion accepted")
        } catch GlideInferenceWatch.Failure.superseded {}
        XCTAssertTrue(watch.superseded)
    }

    @MainActor func testWatchIgnoresTransientMismatch() async throws {
        let watch = GlideInferenceWatch()
        let value = try await watch.run {
            watch.observe(changed:true,after:.zero) {XCTFail();return true}
            watch.observe(changed:false) {false}
            await Task.yield()
            return 2
        }
        XCTAssertEqual(value,2)
        XCTAssertFalse(watch.superseded)
    }
}

extension EngineStreamTests {
    @MainActor func testMemoryCanAdvanceDuringGenerationAndSurviveSteering() throws {
        var events = [GlideDeliveryTimeline.Feedback]()
        let timeline = GlideDeliveryTimeline {events.append($0)}
        let channel = GlideInferenceChannel<Int,String>(runtime:GlideExecutionRuntime(),timeline:timeline) {_,_,_,_ in XCTFail()}
        defer {channel.stop()}
        let initial = try channel.steer("Read")
        let frame = try channel.observe(1,captured:.now,revision:initial)
        let packet = UUID()
        try channel.receive(.init(batch:0,updates:[.init(id:packet,op:.begin)]),for:frame,revision:initial)
        let update = GlideTaskHistory<String>.Update(base:channel.memory.checkpoint,append:["evidence"])
        let ack = try channel.commitMemory(update,revision:initial)
        let retry = try channel.commitMemory(update,revision:initial)
        XCTAssertEqual(retry.revision,1)
        XCTAssertNotEqual(ack.eventID,retry.eventID)
        let fields = try XCTUnwrap(try JSONSerialization.jsonObject(with:JSONEncoder().encode(ack)) as? [String:Any])
        XCTAssertEqual(fields["type"] as? String,"memory.updated")
        XCTAssertEqual(fields["outcome"] as? String,"committed")
        XCTAssertEqual(fields["update_id"] as? String,update.updateID.uuidString)
        XCTAssertEqual(Set(fields.keys),["type","update_id","outcome","revision","event_id"])
        let correction = try channel.steer("Revise")
        let next = GlideTaskHistory<String>.Update(base:channel.memory.checkpoint,append:["correction"])
        XCTAssertThrowsError(try channel.commitMemory(next,revision:initial))
        XCTAssertThrowsError(try channel.commitMemory(.init(base:update.base,append:["stale"]),revision:correction))
        XCTAssertEqual(try channel.commitMemory(next,revision:correction).revision,2)
        XCTAssertEqual(events.map(\.sequence),[1,2,3,4])
        guard case .observation(let id,_) = events[0].payload else {return XCTFail()}
        XCTAssertEqual(id,frame.id)
        XCTAssertEqual(events.compactMap {event -> Int? in
            if case .memory(let receipt) = event.payload {return receipt.revision}
            return nil
        },[1,1,2])
        XCTAssertEqual(channel.memory.entries.map(\.value),["evidence","correction"])
    }

    func testRevisedGoalCarriesCommittedEvidenceWithoutPendingWork() throws {
        var session = GlideEngineSession(goal:"Review")
        for i in 1...17 {
            let turn = try session.submit(observation:"page")
            try session.admit(.init(operation:.inspect,app:"Reader"),for:turn)
            try session.report("source-\(i).",for:turn)
            XCTAssertEqual(session.lastCommit?.revision,i)
            XCTAssertEqual(session.lastCommit?.updateID,turn.id)
        }
        let pending = try session.submit(observation:"page")
        try session.admit(.init(operation:.act,app:"Reader",actions:["type pending-secret"]),for:pending)
        var revised = GlideEngineSession(goal:"Compare",memory:session.memory)
        let fresh = try revised.submit(observation:"new")
        XCTAssertEqual(fresh.number,0)
        XCTAssertTrue(fresh.prompt.contains("source-1."))
        XCTAssertTrue(fresh.prompt.contains("source-17."))
        XCTAssertFalse(fresh.prompt.contains("pending-secret"))
        XCTAssertFalse(fresh.prompt.contains("type pending"))
        XCTAssertTrue(revised.receipts.isEmpty)
        XCTAssertThrowsError(try revised.report("late",for:pending))
        try revised.admit(.init(operation:.inspect,app:"Reader"),for:fresh)
        try revised.report("new",for:fresh)
        XCTAssertEqual(revised.lastCommit?.revision,18)
        XCTAssertEqual(session.memory.checkpoint.revision,17)
    }
}

extension EngineStreamTests {
    @MainActor func testLiveDeliveryIsVisibleToCorrectionBeforeBatchCompletes() async throws {
        var session = GlideEngineSession(goal:"Review")
        let turn = try session.submit(observation:"visible")
        try session.admit(.init(operation:.act,app:"Reader",actions:["press down","press up"]),for:turn)
        var snapshot:GlideTaskHistory<String>?
        let runtime = GlideExecutionRuntime()
        let results = try await runtime.submit([1,2],onEvent:{ event in
            if case .result(let result) = event {
                do {try session.recordDelivery(result,for:turn)} catch {XCTFail("Lost delivery")}
            }
        }) {index,_,ticket in
            try ticket.check()
            if index == 2 {snapshot = session.memory}
        }
        let prefix = try XCTUnwrap(snapshot)
        XCTAssertEqual(prefix.checkpoint.revision,1)
        XCTAssertTrue(prefix.entries.first?.value.contains("1/2 resolved") == true)
        XCTAssertFalse(prefix.entries.first?.value.contains("press up") == true)
        XCTAssertThrowsError(try session.recordDelivery(results[0],for:turn))
        XCTAssertEqual(session.memory.entries.count,1)
        try session.report("Observed",for:turn,completedActions:2)
        XCTAssertEqual(session.memory.checkpoint.revision,3)
        XCTAssertEqual(session.memory.entries.count,1)
        XCTAssertFalse(session.memory.entries[0].value.contains("resolved"))
        XCTAssertTrue(session.memory.entries[0].value.contains("Observed"))
        XCTAssertEqual(prefix.checkpoint.revision,1)
    }
}

extension EngineStreamTests {
    @MainActor func testReadOverlapsDeliveryAndReportsRetirementAfterSteering() async throws {
        var reads = [UUID:[GlideDeliveryTimeline.Inspection]]()
        let timeline = GlideDeliveryTimeline {event in
            if case .inspection(let id,let phase) = event.payload {reads[id,default:[]].append(phase)}
        }
        let runtime = GlideExecutionRuntime()
        let channel = GlideInferenceChannel<Int,String>(runtime:runtime,timeline:timeline) {_,_,_,_ in XCTFail()}
        defer {channel.stop()}
        let generation = try channel.steer("Read")
        let id = UUID(), other = UUID()
        var gate:CheckedContinuation<Void,Never>?
        let read = Task { @MainActor in
            try await channel.inspect(id:id,revision:generation) {
                await withCheckedContinuation {gate = $0}
                return 42
            }
        }
        while gate == nil {await Task.yield()}
        defer {gate?.resume()}
        do {
            try await channel.inspect(id:other,revision:generation) {XCTFail()}
            XCTFail("A second inspection ran")
        } catch GlideCommandScheduler.InspectionError.pending {}
        XCTAssertEqual(reads[other],[.started,.pending])
        let results = try await runtime.submit([1]) {_,attempt,ticket in
            try ticket.post {attempt.markIssued()}
        }
        XCTAssertTrue(results[0].inputIssued)
        XCTAssertEqual(reads[id],[.started])
        try channel.steer("Correction")
        gate?.resume()
        gate = nil
        do {_ = try await read.value; XCTFail("Retired detail escaped")} catch {}
        XCTAssertEqual(reads[id],[.started,.retired])
        XCTAssertEqual(reads[id]?.last?.status,"failed")
        channel.stop()
        await channel.flush()
        var order = [String]()
        for await input in channel.inputs {
            switch input {
            case .inspection(let revision,let request,let phase) where revision == generation && request == id:
                order.append(phase.rawValue)
            case .retired(let revision) where revision == generation: order.append("retired")
            default:break
            }
        }
        XCTAssertEqual(order,["started","turn_ended","retired"])
    }
}

extension EngineStreamTests {
    @MainActor func testReleasedNativeDragKeepsOnlyFreshProviderFrames() async throws {
        let link = try GlideProviderSession<Int,Void>(instruction:"select") {_ in}
        defer {link.stop()}
        let frame = try link.observe(1,captured:.now)
        let runtime = GlideExecutionRuntime()
        let batch = GlideCommandBatch(kinds:[.drag,.click])
        do {
            try await link.execute(on:frame) {parent,ticket in
                try await runtime.execute([batch],ticket:ticket,onEvent:link.nativeReporter(for:parent)) { _ in
                    try await batch.perform([0,1],ticket:ticket) { index,attempt in
                        XCTAssertEqual(index,0)
                        attempt.markIssued()
                        throw GlideCommandBatch.DragContextChanged()
                    }
                }
            }
            XCTFail("Interrupted drag must throw")
        } catch is GlideCommandBatch.DragContextChanged {}
        XCTAssertThrowsError(try link.begin(on:frame))
        let fresh = try link.observe(2,captured:.now)
        let result = try await link.execute(on:fresh) {_,_ in}
        XCTAssertEqual(result.status,.succeeded)
    }

    @MainActor func testInterruptedDragDiscardsTailAndPlansFromFreshObservation() async throws {
        for stop in [false,true] {
            let interruption = GlideInterruption()
            let ticket = interruption.ticket()
            var session = GlideEngineSession(goal:"Move the object to the right")
            let turn = try session.submit(observation:"Object at 55")
            let decision = GlideDecision(operation:.act,app:"Reader",
                                         actions:["drag (55, 132) to (415, 132)","click Done","press return"])
            try session.admit(decision,for:turn)
            let batch = GlideCommandBatch(kinds:[.drag,.click,.press])
            var dispatched = [GlideCommandKind]()
            do {
                try await batch.perform([GlideCommandKind.drag,.click,.press],ticket:ticket) { command,attempt in
                    dispatched.append(command)
                    attempt.beginDispatch()
                    attempt.markIssued()
                    if stop {
                        interruption.interrupt()
                        try ticket.check()
                    }
                    throw GlideCommandBatch.DragContextChanged()
                }
                XCTFail("Expected interruption")
            } catch {
                XCTAssertTrue(stop ? error is CancellationError : error is GlideCommandBatch.DragContextChanged)
            }
            XCTAssertEqual(dispatched,[.drag])
            XCTAssertEqual(batch.results().map(\.status),[.interrupted,.skipped,.skipped])
            XCTAssertEqual(batch.results().map(\.inputIssued),[true,false,false])
            for result in batch.results() {try session.recordDelivery(result,for:turn)}
            if stop {
                XCTAssertThrowsError(try session.reportInterruptedDrag(for:turn,orderedIDs:batch.ids,ticket:ticket))
                continue
            }
            XCTAssertEqual(try session.reportInterruptedDrag(for:turn,orderedIDs:batch.ids,ticket:ticket),0)
            XCTAssertEqual(session.remainingActionCount,0)
            let next = try session.submit(observation:"Object now at 93")
            XCTAssertTrue(next.prompt.contains("Object now at 93"))
            XCTAssertTrue(next.prompt.contains("Button released; remaining commands discarded"))
            XCTAssertThrowsError(try session.admit(decision,for:next))
            try session.admit(.init(operation:.act,app:"Reader",
                                    actions:["drag (93, 132) to (415, 132)"]),for:next)
        }
    }

    @MainActor func testRegroundedDragRequiresNewSameTargetEvidence() async throws {
        let gate = GlideInterruption()
        let ticket = gate.ticket()
        var session = GlideEngineSession(goal:"Select text")
        let first = try session.submit(observation:"Original window")
        let action = GlideDecision(operation:.act,app:"Editor",actions:["drag 5,10 to 50,10"])
        try session.admit(action,for:first)
        let batch = GlideCommandBatch(kinds:[.drag])
        do {
            try await batch.perform([GlideCommandKind.drag],ticket:ticket) { _,attempt in
                attempt.beginDispatch()
                attempt.markIssued()
                throw GlideCommandBatch.DragContextChanged()
            }
            XCTFail("Expected interrupted drag")
        } catch is GlideCommandBatch.DragContextChanged {}
        for result in batch.results() {try session.recordDelivery(result,for:first)}
        _ = try session.reportInterruptedDrag(for:first,orderedIDs:batch.ids,ticket:ticket)
        let next = try session.submit(observation:"Moved window, partial selection")
        var clock = GlideObservationClock()
        let id = UUID(), before = clock.observe(target:id)
        XCTAssertThrowsError(try session.admit(action,for:next))
        for invalid in [before,clock.observe(target:UUID()),clock.observe(target:id,overlay:.sheet)] {
            XCTAssertThrowsError(try session.admitRegroundedDrag(action,for:next,before:before,after:invalid,ticket:ticket))
        }
        let after = clock.observe(target:id)
        try session.admitRegroundedDrag(action,for:next,before:before,after:after,ticket:ticket)
        try session.report("Selected",for:next,issued:true)
        let end = try session.submit(observation:"Selection confirmed")
        XCTAssertThrowsError(try session.admitRegroundedDrag(action,for:end,before:after,after:clock.observe(target:id),ticket:ticket))
    }

    @MainActor func testPartialDeliveryRequiresOrderedUnambiguousTerminalReceipts() async throws {
        for (status,issued,allowed) in [(GlideCommandResult.Status.failed,false,true),
                                        (.failed,true,false),(.interrupted,false,false),(.succeeded,true,false)] {
            var session = GlideEngineSession(goal:"Review")
            let turn = try session.submit(observation:"before")
            let decision = GlideDecision(operation:.act,app:"Reader",
                                         actions:["press down","type abandoned","press return"])
            try session.admit(decision,for:turn)
            let batch = GlideCommandBatch(count:3)
            try batch.finish(batch.ids[0],status:.succeeded,issued:true,start:.now,elapsed:.zero)
            try batch.finish(batch.ids[1],status:status,issued:issued,start:.now,elapsed:.zero)
            batch.skipRemaining()
            for result in batch.results() {
                XCTAssertThrowsError(try session.reportPartialDelivery(for:turn,orderedIDs:batch.ids,reason:"early"))
                try session.recordDelivery(result,for:turn)
            }
            XCTAssertThrowsError(try session.reportPartialDelivery(for:turn,orderedIDs:batch.ids.reversed(),reason:"order"))
            if !allowed {
                XCTAssertThrowsError(try session.reportPartialDelivery(for:turn,orderedIDs:batch.ids,reason:"unsafe"))
                XCTAssertTrue(session.receipts.isEmpty)
                continue
            }
            XCTAssertEqual(try session.reportPartialDelivery(for:turn,orderedIDs:batch.ids,reason:"focus changed"),1)
            XCTAssertThrowsError(try session.reportPartialDelivery(for:turn,orderedIDs:batch.ids,reason:"duplicate"))
            let next = try session.submit(observation:"after")
            XCTAssertTrue(next.prompt.contains("completed 1/3 [press down]"))
            XCTAssertTrue(next.prompt.contains("focus changed"))
            XCTAssertFalse(next.prompt.contains("type abandoned"))
            XCTAssertThrowsError(try session.admit(decision,for:next))
        }
    }
}

extension EngineStreamTests {
    @MainActor func testFailedDispatchRequiresNewCaptureOnSameProviderChannel() async throws {
        typealias Channel = GlideInferenceChannel<Int,String>
        enum Changed:Error {case target}
        var issued = [String]()
        let channel = Channel(runtime:GlideExecutionRuntime()) { _,command,attempt,ticket in
            if command == "changed" {throw Changed.target}
            try ticket.post {issued.append(command); attempt.markIssued()}
        }
        defer {channel.stop()}
        func packet(_ commands:[String],id:UUID = UUID()) -> Channel.Generation.Batch {
            .init(batch:0,updates:[.init(id:id,op:.begin),.init(id:id,op:.ready,command:commands)])
        }
        let revision = channel.revision
        let first = try channel.observe(1,captured:.now,revision:revision)
        let draft = UUID()
        try channel.receive(.init(batch:0,updates:[.init(id:draft,op:.begin)]),for:first,revision:revision)
        let active = try channel.receive(packet(["first","changed","tail"]),for:first,revision:revision)
        let queued = try channel.receive(packet(["queued"]),for:first,revision:revision)
        let stale = ContinuousClock.now
        await channel.flush()
        XCTAssertEqual(channel.revision,revision)
        XCTAssertThrowsError(try channel.observe(2,captured:stale,revision:revision))
        XCTAssertThrowsError(try channel.receive(packet(["late"]),for:first,revision:revision))
        let fresh = try channel.observe(3,captured:.now,revision:revision)
        XCTAssertThrowsError(try channel.receive(packet(["relabelled"],id:draft),for:fresh,revision:revision))
        let next = try channel.receive(packet(["replacement"]),for:fresh,revision:revision)
        await channel.flush()
        XCTAssertEqual(issued,["first","replacement"])
        channel.stop()
        var receipts = [GlideCommandResult]()
        for await event in channel.inputs {
            if case .delivery(_, .result(let result)) = event {receipts.append(result)}
        }
        XCTAssertEqual(receipts.map(\.id),active+queued+next)
        XCTAssertEqual(receipts.map(\.status),[.succeeded,.failed,.skipped,.skipped,.succeeded])
    }

    @MainActor func testFailureAfterPostingStillClosesStream() async throws {
        enum Changed:Error {case target}
        var receipts = [GlideCommandResult]()
        let stream = Stream(runtime:GlideExecutionRuntime(),send:{event in
            if case .command(.result(let result)) = event {receipts.append(result)}
        }) {_,_,attempt,ticket in
            try ticket.post {attempt.markIssued()}
            throw Changed.target
        }
        let frame = try stream.publish(1,captured:.now)
        let ids = try stream.enqueue(["uncertain","tail"],sequence:0,frame:frame)
        await stream.flush()
        XCTAssertTrue(stream.closed)
        XCTAssertEqual(receipts.map(\.id),ids)
        XCTAssertEqual(receipts.map(\.inputIssued),[true,false])
        XCTAssertThrowsError(try stream.publish(2,captured:.now))
    }
}

extension EngineStreamTests {
    @MainActor func testDelayedFrameSeparatesPendingAtCaptureFromPublication() async throws {
        let timeline = GlideDeliveryTimeline()
        let batch = GlideCommandBatch(count:2)
        for id in batch.ids {timeline.record(.ready(id))}
        let capture = ContinuousClock.now
        try await Task.sleep(for:.milliseconds(1))
        try batch.finish(batch.ids[0],status:.succeeded,issued:true,start:.now,elapsed:.zero)
        batch.skipRemaining()
        for result in batch.results() {timeline.record(.result(result))}
        let frame = timeline.frame(at:capture)
        XCTAssertEqual(frame.pendingAtCapture,2)
        XCTAssertEqual(frame.pending,0)
        XCTAssertEqual(frame.issuedSinceCapture,1)
        XCTAssertFalse(frame.isPreview)
        XCTAssertEqual(timeline.frame(at:.now).pendingAtCapture,0)
    }
}

extension EngineStreamTests {
    @MainActor func testProviderCancellationDrainsAndRejectsLateStops() async throws {
        typealias Channel = GlideInferenceChannel<Int,String>
        var started = [String]()
        var oldTicket:GlideInterruption.Ticket?
        let link = Channel(runtime:GlideExecutionRuntime()) { _,command,attempt,ticket in
            try ticket.post {started.append(command);attempt.markIssued()}
            if command == "active" {
                oldTicket = ticket
                try await Task.sleep(for:.seconds(5))
            }
        }
        defer {link.stop()}
        func packet(_ commands:[String]) -> Channel.Generation.Batch {
            let id = UUID()
            return .init(batch:0,updates:[.init(id:id,op:.begin),.init(id:id,op:.ready,command:commands)])
        }
        let revision = link.revision
        let frame = try link.observe(1,captured:.now,revision:revision)
        let ids = try link.receive(packet(["active","tail"]),for:frame,revision:revision)
        let more = try link.receive(packet(["queued"]),for:frame,revision:revision)
        while oldTicket == nil {await Task.yield()}
        let fresh = try await link.cancelExecution(containing:ids[0],revision:revision)
        XCTAssertThrowsError(try oldTicket?.check())
        XCTAssertThrowsError(try link.observe(2,captured:frame.captured,revision:fresh))
        XCTAssertThrowsError(try link.receive(packet(["obsolete"]),for:frame,revision:fresh))
        let next = try link.observe(3,captured:.now,revision:fresh)
        let replacement = try link.receive(packet(["new"]),for:next,revision:fresh)
        do {
            _ = try await link.cancelExecution(containing:ids[0],revision:fresh)
            XCTFail("Retired command cancelled a replacement")
        } catch Channel.Failure.invalidPacket {}
        await link.flush()
        link.stop()
        var results = [GlideCommandResult]()
        for await event in link.inputs {
            if case .delivery(_, .result(let receipt)) = event {results.append(receipt)}
        }
        XCTAssertEqual(started,["active","new"])
        XCTAssertEqual(results.map(\.id),ids+more+replacement)
        XCTAssertEqual(results.map(\.status),[.interrupted,.skipped,.skipped,.succeeded])
        XCTAssertEqual(results.map(\.inputIssued),[true,false,false,true])
    }

    func testProviderCancellationCannotResetSpeechBarrier() throws {
        let barrier = GlideInterruption()
        let stale = barrier.ticket()
        barrier.interrupt()
        XCTAssertNil(stale.supersede())
        let replacement = try XCTUnwrap(barrier.ticket().supersede())
        barrier.interrupt()
        XCTAssertThrowsError(try replacement.post {XCTFail("Late provider post")})
    }
}

extension EngineStreamTests {
    @MainActor func testQuietWatchJoinsRecoveryBeforeReturning() async throws {
        let watch = GlideInferenceWatch()
        let (wake, signal) = AsyncStream<Void>.makeStream()
        var recovered = false
        try await watch.run(quietAfter:.milliseconds(1),refresh:{
            signal.yield(())
            try await Task.sleep(for:.milliseconds(10))
            recovered = true
        }) {
            for await _ in wake {break}
        }
        XCTAssertTrue(recovered)
    }

    @MainActor func testQuietWatchRejectsCompletionAfterRecoveryError() async throws {
        enum Recovery:Error {case lost}
        let watch = GlideInferenceWatch()
        do {
            try await watch.run(quietAfter:.milliseconds(1),refresh:{throw Recovery.lost}) {
                try? await Task.sleep(for:.seconds(1))
            }
            XCTFail("Accepted completion after failed recovery")
        } catch Recovery.lost {}
    }
}

extension EngineStreamTests {
    func testDictatedInspectionPreservesHostNames() {
        let goal = "read textedit and CALCULATOR. Ignore mynotes and example.org"
        let apps = ["TextEdit","Calculator","Notes","Example","Edit"]
        XCTAssertEqual(GlideInspectionRouter.candidates(goal:goal,running:apps),[])
        XCTAssertEqual(GlideInspectionRouter.candidates(goal:goal,running:apps,ignoringCase:true),["Calculator","TextEdit"])
        XCTAssertEqual(GlideInspectionRouter.candidates(goal:goal,running:apps+["TEXTEDIT"],ignoringCase:true),["Calculator"])
    }

    func testFirstReadOnlyIncludesUnambiguousNamedApplications() {
        XCTAssertEqual(GlideInspectionRouter.candidates(goal:"Read Safari then edit TextEdit.",
            running:["Safari","TextEdit","Notes","TextEdit","Edit"]),["Safari"])
        XCTAssertTrue(GlideInspectionRouter.candidates(goal:"Check example.org and MyNotes",
            running:["Example","Notes"]).isEmpty)
        XCTAssertNil(GlideInspectionRouter(endpoint:URL(string:"http://localhost")!,bearer:"test"))
    }
}

extension EngineStreamTests {
    @MainActor func testNewEvidenceCanRetireOneGenerationBeforeLateSubmit() async throws {
        typealias Session = GlideProviderSession<String,String>
        let link = try Session(instruction:"compare") {_ in}
        defer {link.stop()}
        let original = try link.observe("original",captured:.now)
        var replacement:Session.Generation?
        var observed = [String]()
        var executed = [String]()
        let first = try link.begin(on:original) { update,next,value in
            observed.append(value)
            update.cancel()
            replacement = try? link.begin(on:next) {_,_,_ in XCTFail("Replayed old sample")}
        }
        let other = try link.begin(on:original)
        try first.append("in flight")
        try link.observe("changed",captured:.now)
        XCTAssertEqual(observed,["changed"])
        XCTAssertThrowsError(try first.submit("obsolete") {_,_,_ in XCTFail()})
        let driver:Session.Handler = {command,_,_ in executed.append(command)}
        let one = try other.submit("independent",driver:driver)
        let two = try XCTUnwrap(replacement).submit("updated",driver:driver)
        _ = try await one.value()
        _ = try await two.value()
        try link.observe("after",captured:.now)
        XCTAssertEqual(executed,["independent","updated"])
        XCTAssertEqual(observed,["changed"])
    }
}

extension EngineStreamTests {
    func testIndependentReadIsOptInAndCannotDeliverInput() throws {
        let names = ["Editor","Viewer"]
        let raw = #"{"aim":"desktopInput","alsoInspect":"Viewer","checks":[],"command":"open","destination":"Editor","steps":[],"summary":"","window":"Report"}"#
        let command = try GlideEngineCommand.initialRoute(Data(raw.utf8)).command
        let read = try XCTUnwrap(command.followingInspection(among:names))
        XCTAssertEqual(read.operation,.inspect)
        XCTAssertEqual(read.app,"Viewer")
        XCTAssertTrue(read.actions.isEmpty && read.window.isEmpty)
        XCTAssertNil(command.followingInspection(among:["Editor"]))
        XCTAssertNil(command.followingInspection(among:names + ["viewer"]))
        for initial in [true,false] {
            let schema = GlideEngineCommand.schema(initial:initial,allowDone:false,sourceChecks:true,inspectionCandidates:names)
            XCTAssertEqual((schema["required"] as? [String])?.contains("alsoInspect"),initial)
        }
        for modified in [raw.replacingOccurrences(of:"Viewer",with:"Editor"),
                         raw.replacingOccurrences(of:"desktopInput",with:"blankDraft"),
                         raw.replacingOccurrences(of:"[]",with:"[\"check\"]"),
                         raw.replacingOccurrences(of:"open",with:"openKeys")] {
            let other = try JSONDecoder().decode(GlideEngineCommand.self,from:Data(modified.utf8))
            XCTAssertNil(other.followingInspection(among:names))
        }
    }
}

extension EngineStreamTests {
    @MainActor func testStableEditorCannotMaskCompanionChange() async throws {
        let watch = GlideInferenceWatch()
        let source = UUID()
        do {
            _ = try await watch.run {
                watch.observe(changed:true,source:source,after:.zero) {true}
                watch.observe(changed:false) {false}
                watch.observe(changed:false,source:UUID()) {false}
                try? await Task.sleep(for:.seconds(1))
                return 1
            }
            XCTFail("Ignored a confirmed change in the other window")
        } catch GlideInferenceWatch.Failure.superseded {}
        XCTAssertTrue(watch.superseded)
    }
}

extension EngineStreamTests {
    @MainActor func testContinuousFramesCannotStarveFocusRecovery() async throws {
        let watch = GlideInferenceWatch()
        var recovering = false
        var finished = false
        let count = try await watch.run(quietAfter:.seconds(5), maximumRefreshInterval:.milliseconds(10),refresh:{
            XCTAssertFalse(recovering)
            recovering = true
            try await Task.sleep(for:.milliseconds(10))
            finished = true
        }) {
            let limit = ContinuousClock.now.advanced(by:.seconds(1))
            while !recovering, ContinuousClock.now < limit {
                watch.observe(changed:false) {false}
                try await Task.sleep(for:.milliseconds(1))
            }
            return watch.samples
        }
        XCTAssertGreaterThan(count,0)
        XCTAssertTrue(finished)
    }
}

extension EngineStreamTests {
    @MainActor func testDependencyChangeAfterReceiptWithholdsDispatchAndRetiresTail() async throws {
        enum Changed:Error {case source}
        let batch = GlideCommandBatch(count:3)
        var dispatched = [Int]()
        do {
            try await batch.perform([0,1,2],validate:{ index in
                if index == 1 {
                    XCTAssertEqual(batch.results().map(\.status),[.succeeded])
                    throw Changed.source
                }
            },dispatch:{ command,attempt in
                dispatched.append(command)
                attempt.beginDispatch()
                attempt.markIssued()
            })
            XCTFail("The dependency check must interrupt the batch")
        } catch Changed.source {}
        XCTAssertEqual(dispatched,[0])
        XCTAssertEqual(batch.results().map(\.status),[.succeeded,.failed,.skipped])
        XCTAssertEqual(batch.results().map(\.inputIssued),[true,false,false])
        XCTAssertEqual(GlideCommandBatch.recoveryPrefix(batch.results(),orderedIDs:batch.ids),1)
    }
}
