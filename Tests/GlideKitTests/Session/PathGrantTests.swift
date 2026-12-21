import XCTest
import GlideKit

final class PathGrantTests: XCTestCase {
    func testTrustedInputAndReplacement() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let src = root.appendingPathComponent("source.md")
        let other = root.appendingPathComponent("other.md")
        let dest = root.appendingPathComponent("result.zip")
        let link = root.appendingPathComponent("alias.md")
        try Data("one".utf8).write(to: src)
        try Data("two".utf8).write(to: other)
        try fm.createSymbolicLink(at: link, withDestinationURL: src)
        let grant = GlidePathGrant.composerRequest("Read source.md and alias.md in \(root.path). Save result.zip inside \(root.path).")
        XCTAssertTrue(grant.allowsRead(src))
        XCTAssertFalse(grant.allowsRead(other))
        XCTAssertFalse(grant.allowsRead(link))
        XCTAssertTrue(grant.namesOutput(dest))
        XCTAssertFalse(grant.namesOutput(src))
        XCTAssertFalse(grant.namesOutput(other))
        XCTAssertFalse(GlidePathGrant.composerRequest("Do not save result.zip inside \(root.path)").namesOutput(dest))
        XCTAssertTrue(GlidePathGrant.composerRequest("Save \(dest.path)").namesOutput(dest))
        let empty = root.appendingPathComponent("empty.txt")
        try Data().write(to: empty)
        let update = GlidePathGrant(read: [empty, link], folders: [link])
        XCTAssertTrue(update.allowsRead(empty))
        XCTAssertFalse(update.protectedOriginals.contains(link))
        XCTAssertFalse(update.baselineFolders.contains(link))
        try Data("completed".utf8).write(to: dest)
        let continued = GlidePathGrant(continuing: grant, adding: update)
        XCTAssertTrue(continued.namesOutput(dest))
        XCTAssertTrue(continued.allowsRead(empty))
        XCTAssertTrue(continued.allowsRead(src))
        try fm.removeItem(at: dest)
        try fm.moveItem(at: src, to: root.appendingPathComponent("original.md"))
        try fm.moveItem(at: other, to: src)
        XCTAssertFalse(grant.allowsRead(src))
        XCTAssertFalse(GlidePathGrant(continuing: continued, adding: GlidePathGrant(read: [src])).allowsRead(src))
        try fm.createSymbolicLink(at: dest, withDestinationURL: src)
        XCTAssertFalse(grant.namesOutput(dest))
    }
}
