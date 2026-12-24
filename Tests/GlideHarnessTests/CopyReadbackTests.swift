import XCTest
import GlideHarness

final class CopyReadbackTests: XCTestCase {
    func testRenameReplacementAndVerifiedSave() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("before")
        let b = root.appendingPathComponent("after")
        try Data("first".utf8).write(to: a)
        let first = try GlideFileDelivery(createdFile: a).fileIdentity
        var facts = GlideCopyReadback<String>()
        facts.record("original", id: first, owner: 20)
        try FileManager.default.moveItem(at: a, to: b)
        let renamed = try GlideFileDelivery(createdFile: b).fileIdentity
        XCTAssertEqual(facts.value(for: renamed, owner: 20), "original")
        XCTAssertNil(facts.value(for: renamed, owner: 21))
        try Data("other".utf8).write(to: a)
        let next = try GlideFileDelivery(createdFile: a).fileIdentity
        XCTAssertNil(facts.value(for: next, owner: 20))
        facts.verifiedSave(from: first, to: next, owner: 21)
        XCTAssertNil(facts.value(for: next, owner: 20))
        facts.verifiedSave(from: first, to: next, owner: 20)
        facts.record("later", id: next, owner: 20)
        XCTAssertEqual(facts.value(for: next, owner: 20), "original")
        XCTAssertNil(facts.value(for: first, owner: 20))
        XCTAssertEqual(facts.count, 1)
    }
}
