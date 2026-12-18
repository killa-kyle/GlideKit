import XCTest
import GlideKit

final class DebugLogTests: XCTestCase {
    func testActivityIsOptInAndSeparateFromRawText() async {
        await MainActor.run {
            let log = GlideDebugLog()
            log.enabled = true
            log.describe("private task")
            XCTAssertTrue(log.entries.isEmpty)
            log.includesActivity = true
            log.record(.started,activity:"private task")
            XCTAssertEqual(log.entries.last?.activity,"private task")
            XCTAssertFalse(log.entries.last!.text.contains("private task"))
            log.clear()
            XCTAssertTrue(log.entries.isEmpty)
        }
    }
    func testOptInRetentionAndClearing() async {
        await MainActor.run {
            let log = GlideDebugLog(capacity:2)
            log.record(.started)
            XCTAssertTrue(log.entries.isEmpty)
            log.enabled = true
            log.record(.request(1))
            log.record(.duration(.firstChunk,.milliseconds(250)))
            log.record(.decision(1,.act,3,.seconds(1)))
            XCTAssertEqual(log.entries.map(\.id),[2,3])
            XCTAssertTrue(log.entries[0].text.contains("First chunk"))
            XCTAssertTrue(log.entries[1].text.contains("3 actions"))
            log.clear()
            XCTAssertTrue(log.entries.isEmpty)
            log.enabled = false
            log.record(.stream(3,25))
            XCTAssertTrue(log.entries.isEmpty)
        }
    }
}
