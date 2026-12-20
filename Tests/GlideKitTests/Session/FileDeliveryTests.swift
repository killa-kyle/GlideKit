import XCTest
@testable import GlideKit

final class FileDeliveryTests: XCTestCase {
    func testDeliveryAndLostReceipt() throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let folder = base.appendingPathComponent("New Folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let from = base.appendingPathComponent("Origin.txt"), to = folder.appendingPathComponent("Result.txt")
        try Data("content".utf8).write(to: from)
        let move = try GlideFileDelivery(createdFile: from)
        try move.deliver(to: to)
        try move.deliver(to: to)
        XCTAssertEqual(try Data(contentsOf: to), Data("content".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: from.path))
    }

    func testConflictAndReplacedSource() throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let from = base.appendingPathComponent("New.txt"), to = base.appendingPathComponent("Original.txt")
        try Data([1]).write(to: from)
        try Data([2]).write(to: to)
        let move = try GlideFileDelivery(createdFile: from)
        XCTAssertThrowsError(try move.deliver(to: to))
        XCTAssertEqual(try Data(contentsOf: to), Data([2]))
        try FileManager.default.moveItem(at: from, to: base.appendingPathComponent("Elsewhere.txt"))
        try Data([3]).write(to: from)
        XCTAssertThrowsError(try move.deliver(to: base.appendingPathComponent("Other.txt")))
        let link = base.appendingPathComponent("Link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: from)
        XCTAssertThrowsError(try GlideFileDelivery(createdFile: link))
    }
}

extension FileDeliveryTests {
    func testEachOutputHasItsOwnDestination() {
        let folder = URL(fileURLWithPath: "/work/Final v2", isDirectory: true)
        let output = folder.appendingPathComponent("diagram.png")
        let goal = "Save draft.txt. Put the copy in /work/Final v2 as diagram.png."
        XCTAssertTrue(GlideFileDelivery.namesDestination(output, in: goal))
        XCTAssertFalse(GlideFileDelivery.namesDestination(folder.appendingPathComponent("draft.txt"), in: goal))
        XCTAssertTrue(GlideFileDelivery.namesDestination(output, in: "Save diagram.png inside /work/Final v2."))
        XCTAssertTrue(GlideFileDelivery.namesDestination(output, in: "Export to /work/Final v2/diagram.png"))
        XCTAssertFalse(GlideFileDelivery.namesDestination(output, in: "Export to /work/Final v2/diagram.png.bak"))
        XCTAssertFalse(GlideFileDelivery.namesDestination(output, in: "Export otherdiagram.png to /work/Final v2"))
    }
}
