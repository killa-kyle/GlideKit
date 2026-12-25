import XCTest
@testable import GlideCore

final class EvidenceStreamTests:XCTestCase {
    @MainActor func testChangedDuringSendBeforeAndAfterSuccessorOpens() async throws {
        for opensFirst in [false,true] {
            var calls = [Int]()
            var stream:GlideEvidenceStream<Int>!
            stream = GlideEvidenceStream { permit in
                calls.append(permit)
                if permit == 1 {
                    if opensFirst {stream.open(2)}
                    XCTAssertTrue(stream.changed())
                    await Task.yield()
                    XCTAssertTrue(stream.changed())
                    if !opensFirst {stream.open(2)}
                }
                return .sent
            }
            defer {stream.cancel();stream = nil}
            XCTAssertTrue(stream.changed())
            stream.open(1)
            try await stream.drain()
            XCTAssertEqual(calls,[1,2])
            XCTAssertEqual(stream.signals,3)
            XCTAssertEqual(stream.sent,2)
            XCTAssertNotNil(stream.lastChangeToSend)
            XCTAssertFalse(stream.pending)
        }
    }

    @MainActor func testUnchangedRetainsPermitAndMissingSuccessorRejectsFinal() async throws {
        var samples = [String]()
        let stream = GlideEvidenceStream<String> { id in
            samples.append(id)
            return samples.count == 1 ? .unchanged : .sent
        }
        stream.open("turn")
        stream.changed()
        try await stream.drain()
        stream.changed()
        try await stream.drain()
        XCTAssertEqual(stream.unchanged,1)
        XCTAssertEqual(samples,["turn","turn"])
        stream.changed()
        do {try await stream.drain(); XCTFail("Accepted outdated evidence")}
        catch GlideEvidenceStream<String>.Failure.unsent {}
        stream.open("successor")
        try await stream.drain()
        XCTAssertEqual(samples.last,"successor")
        stream.cancel()
        XCTAssertFalse(stream.changed())
    }

    @MainActor func testDuplicatePermitAndCaptureErrorAreTerminal() async throws {
        let stream = GlideEvidenceStream<Int> { _ in .sent }
        stream.open(17)
        stream.changed()
        try await stream.drain()
        stream.open(17)
        do {try await stream.drain(); XCTFail("Reused permit")}
        catch GlideEvidenceStream<Int>.Failure.invalidPermit {}
        enum Lost:Error {case grant}
        let failed = GlideEvidenceStream<UUID> { _ in throw Lost.grant }
        failed.open(UUID())
        failed.changed()
        do {try await failed.drain(); XCTFail("Admitted failed capture")}
        catch Lost.grant {}
        XCTAssertFalse(failed.changed())
    }
}

extension EvidenceStreamTests {
    @MainActor func testResampleRetainsPermitAndCompletionStopsRecapture() async throws {
        var calls = [Int]()
        let stream = GlideEvidenceStream<Int> { id in
            calls.append(id)
            return calls.count == 1 ? .resample : .sent
        }
        stream.open(3)
        stream.changed()
        try await stream.drain()
        XCTAssertEqual(calls,[3,3])
        XCTAssertEqual(stream.discarded,1)
        XCTAssertEqual(stream.sent,1)
        try await stream.finish()
        stream.changed()
        XCTAssertTrue(stream.pending)
        let moving = GlideEvidenceStream<Int> { _ in .resample }
        moving.open(1)
        moving.changed()
        do {try await moving.finish(); XCTFail("Stale decision accepted")}
        catch GlideEvidenceStream<Int>.Failure.unsent {}
    }
}

extension EvidenceStreamTests {
    @MainActor func testContinuousInputUsesOneGenerationForRepeatedWrites() async throws {
        var writes = [Int]()
        let stream = GlideEvidenceStream<Int>(prepare:{
            .ready {id in writes.append(id);return .sent}
        })
        stream.openContinuous(8)
        for _ in 0..<3 {
            stream.changed()
            try await stream.drain()
        }
        try await stream.finish()
        XCTAssertEqual(writes,[8,8,8])
    }

    @MainActor func testPreparationOverlapsWaitAndReplacesUnsentCapture() async throws {
        var captures = 0, writes = [Int]()
        let stream = GlideEvidenceStream<Int>(prepare:{
            captures += 1
            let sample = captures
            return .ready {_ in writes.append(sample);return .sent}
        })
        for _ in 0..<2 {
            stream.changed()
            do {try await stream.drain();XCTFail("Unsent capture admitted")}
            catch GlideEvidenceStream<Int>.Failure.unsent {}
        }
        XCTAssertTrue(writes.isEmpty)
        XCTAssertEqual(stream.preparedWhileWaiting,2)
        stream.open(9)
        try await stream.finish()
        XCTAssertEqual(writes,[2])
        XCTAssertEqual(stream.discarded,1)
    }

    @MainActor func testContinuousGenerationCannotBeReplaced() async throws {
        let stream = GlideEvidenceStream<Int> {_ in .sent}
        stream.openContinuous(1)
        stream.open(2)
        do {try await stream.finish();XCTFail("Replaced a live generation")}
        catch GlideEvidenceStream<Int>.Failure.invalidPermit {}
    }
}

extension EvidenceStreamTests {
    @MainActor func testOverlappingNotificationsCannotStarveLiveSender() async throws {
        var calls = 0
        var stream:GlideEvidenceStream<Int>!
        stream = GlideEvidenceStream(prepare:{
            calls += 1
            if calls > 1 {return .unchanged}
            stream.changed()
            return .ready { _ in .sent }
        })
        defer {stream.cancel();stream = nil}
        stream.open(12)
        stream.changed()
        try await stream.drain()
        XCTAssertEqual(stream.sent,1)
        XCTAssertEqual(stream.unchanged,1)
        XCTAssertEqual(calls,2)
    }
}

extension EvidenceStreamTests {
    @MainActor func testChangeDuringCaptureRevalidatesWhenTransportOpens() async throws {
        var captured = 0, source = 1, writes = [Int]()
        var stream:GlideEvidenceStream<Int>!
        stream = GlideEvidenceStream(prepare:{
            captured += 1
            let value = source
            if captured == 1 {stream.changed()}
            return .ready { _ in
                guard source == value else {return .resample}
                writes.append(value)
                return .sent
            }
        })
        defer {stream.cancel();stream = nil}
        stream.changed()
        do {try await stream.drain();XCTFail("Unsent evidence")}
        catch GlideEvidenceStream<Int>.Failure.unsent {}
        XCTAssertEqual(captured,1)
        source = 2
        stream.open(4)
        try await stream.drain()
        XCTAssertEqual(writes,[2])
        XCTAssertEqual(stream.discarded,1)
        XCTAssertEqual(stream.preparedWhileWaiting,1)
    }
}
