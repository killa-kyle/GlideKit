import XCTest
import GlideKit

final class ObservedStartTests:XCTestCase {
    func testDeclarationAndActionTogether() throws {
        let fields = try XCTUnwrap(GlideEngineCommand.observedStartSchema["properties"] as? [String:Any])
        let kinds = try XCTUnwrap((fields["command"] as? [String:Any])?["enum"] as? [String])
        XCTAssertNotNil(fields["aim"])
        XCTAssertNotNil(fields["checks"])
        XCTAssertTrue(kinds.contains("act") && kinds.contains("done"))
        XCTAssertFalse(kinds.contains("openKeySeries"))
        let bytes = Data(#"{"aim":"desktopInput","checks":[],"command":"act","destination":"Editor","steps":["press command+a",{"lines":["Heading","Body"]}],"summary":"Replaced","window":""}"#.utf8)
        let route = try GlideEngineCommand.observedStart(bytes)
        XCTAssertEqual(route.decision.operation,.act)
        XCTAssertEqual(route.outcome,.input)
        XCTAssertThrowsError(try GlideEngineCommand.initialRoute(bytes))
    }

    func testRefreshedReadCannotEscalate() throws {
        let fields = try XCTUnwrap(GlideEngineCommand.refreshedReadSchema["properties"] as? [String:Any])
        let kinds = try XCTUnwrap((fields["command"] as? [String:Any])?["enum"] as? [String])
        XCTAssertEqual(Set(kinds),["done","blocked"])
        let edit = Data(#"{"aim":"readOnly","checks":[],"command":"act","destination":"Editor","steps":["press command+a"],"summary":"","window":""}"#.utf8)
        XCTAssertThrowsError(try GlideEngineCommand.observedStart(edit,replyOnly:true))
        let read = Data(#"{"aim":"readOnly","checks":[],"command":"done","destination":"","steps":[],"summary":"Current result","window":""}"#.utf8)
        XCTAssertEqual(try GlideEngineCommand.observedStart(read,replyOnly:true).decision.operation,.done)
    }

    func testReadCanFinishButUnverifiedWorkCannot() throws {
        func finish(_ aim:String,_ labels:[String]) throws {
            let data = try JSONSerialization.data(withJSONObject:["aim":aim,"checks":labels,"command":"done",
                "steps":[],"destination":"","window":"","summary":"Observed"] as [String:Any])
            _ = try GlideEngineCommand.observedStart(data)
        }
        try finish("readOnly",[])
        XCTAssertThrowsError(try finish("desktopInput",[]))
        XCTAssertThrowsError(try finish("blankDraft",[]))
        XCTAssertThrowsError(try finish("readOnly",["Pending"]))
    }
}
