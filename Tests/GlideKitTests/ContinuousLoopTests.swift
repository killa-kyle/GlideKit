import XCTest
import GlideKit

final class ContinuousLoopTests: XCTestCase {
    func testProgressRequiresCorrelatedReceipts() throws {
        var session = GlideEngineSession(goal:"Compare")
        var loop = GlideContinuousLoop()
        let first = try session.submit(observation:"")
        try session.admit(.init(operation:.open,app:"A"),for:first)
        try loop.enqueue([.init(operation:.act,app:"A",actions:["keys abc"]),
                          .init(operation:.open,app:"B")],after:first)
        try session.report("opened",for:first)
        let next = try session.submit(observation:"A")
        let command = try XCTUnwrap(loop.next(in:session,for:next,app:"A",window:"",observed:true))
        XCTAssertEqual(command.actions,["press a","press b","press c"])
        try session.admit(command,for:next)
        try session.report("partial",for:next,completedActions:2)
        let last = try session.submit(observation:"ab")
        XCTAssertNil(loop.next(in:session,for:last,app:"A",window:"",observed:true))
        XCTAssertEqual(loop.remaining,0)
        try session.admit(.init(operation:.inspect,app:"A"),for:last)
    }

    func testDropStaleOrMismatchedInput() throws {
        for variant in 0...4 {
            var session = GlideEngineSession(goal:"Write")
            var loop = GlideContinuousLoop()
            let turn = try session.submit(observation:"")
            try session.admit(.init(operation:.open,app:"Editor",window:"Draft"),for:turn)
            try loop.enqueue([.init(operation:.act,app:"Editor",actions:["press a"])],after:turn)
            try session.report("selected",for:turn)
            let current = try session.submit(observation:"draft")
            if variant == 4 {session.stop()}
            XCTAssertNil(loop.next(in:session,for:variant == 3 ? turn : current,
                                   app:variant == 0 ? "Other":"Editor",
                                   window:variant == 1 ? "Other":"Draft",observed:variant != 2))
            XCTAssertEqual(loop.remaining,0)
        }
    }

    func testRejectQueuedCompletionAndInvalidTail() throws {
        var session = GlideEngineSession(goal:"Read")
        var loop = GlideContinuousLoop()
        let turn = try session.submit(observation:"")
        let action = GlideDecision(operation:.act,app:"App",actions:["press a"])
        XCTAssertThrowsError(try loop.enqueue([action,.init(operation:.done,app:"App")],after:turn))
        XCTAssertThrowsError(try loop.enqueue([action,.init(operation:.act,app:"App",actions:["keys a b"])],after:turn))
        XCTAssertEqual(loop.remaining,0)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(GlideContinuousLoop.schema))
    }
}
