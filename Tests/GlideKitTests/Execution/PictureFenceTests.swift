import CoreMedia
import XCTest
@testable import GlideCore

final class PictureFenceTests:XCTestCase {
    private func t(_ n:Int64) -> CMTime {CMTime(value:n,timescale:1000)}

    func testLateEncoderCompletionCannotCrossBarrier() throws {
        let gate = GlidePictureFence()
        XCTAssertNil(gate.reserve(.invalid))
        let early = try XCTUnwrap(gate.reserve(t(20)))
        XCTAssertTrue(gate.advance(after:t(10)))
        XCTAssertFalse(gate.commit(early))
        XCTAssertFalse(gate.advance(after:t(9)))
        XCTAssertNil(gate.reserve(t(10)))
        let a = try XCTUnwrap(gate.reserve(t(11)))
        let b = try XCTUnwrap(gate.reserve(t(12)))
        XCTAssertTrue(gate.commit(b,pictureTime:100))
        XCTAssertFalse(gate.commit(a,pictureTime:101))
        XCTAssertTrue(gate.advance(after:t(13)))
        let next = try XCTUnwrap(gate.reserve(t(14)))
        XCTAssertFalse(gate.commit(next,pictureTime:100))
        XCTAssertTrue(gate.commit(next,pictureTime:101))
    }
    func testLookupReentryAndStop() throws {
        let gate = GlidePictureFence()
        let prior = try XCTUnwrap(gate.reserve(t(1)))
        let first = try XCTUnwrap(gate.beginLookup())
        let second = try XCTUnwrap(gate.beginLookup())
        gate.finishLookup(first)
        gate.finishLookup(first)
        XCTAssertNil(gate.reserve(t(2)))
        gate.finishLookup(second)
        XCTAssertFalse(gate.commit(prior))
        let next = try XCTUnwrap(gate.reserve(t(3)))
        XCTAssertFalse(GlidePictureFence().commit(next))
        gate.stop()
        XCTAssertFalse(gate.commit(next))
        XCTAssertNil(gate.reserve(t(4)))
        XCTAssertNil(gate.beginLookup())
    }
}
