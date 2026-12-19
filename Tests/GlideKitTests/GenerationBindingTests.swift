import XCTest
import GlideKit

final class GenerationBindingTests:XCTestCase {
    func testContinuousEvidenceCannotOvertakeAcknowledgment() throws {
        let first = UUID(), next = UUID(), last = UUID(), generation = UUID()
        var binding = GlideGenerationBinding(initial:first)
        try binding.acknowledge(first,on:generation)
        try binding.submit(next)
        try binding.submit(last)
        XCTAssertThrowsError(try binding.requireCurrent(first,on:generation))
        try binding.acknowledge(next,on:generation)
        XCTAssertThrowsError(try binding.requireCurrent(last,on:generation))
        try binding.acknowledge(last,on:generation)
        try binding.requireCurrent(last,on:generation)
        XCTAssertEqual(binding.continued,2)
        XCTAssertEqual(binding.replaced,0)
        XCTAssertThrowsError(try binding.acknowledge(next,on:generation))
        XCTAssertThrowsError(try binding.submit(first))
    }

    func testReplacementCannotReviveRetiredGeneration() throws {
        let first = UUID(), next = UUID(), last = UUID(), a = UUID(), b = UUID()
        var binding = GlideGenerationBinding(initial:first)
        try binding.acknowledge(first,on:a)
        try binding.submit(next)
        try binding.acknowledge(next,on:b)
        XCTAssertThrowsError(try binding.requireCurrent(next,on:a))
        try binding.submit(last)
        XCTAssertThrowsError(try binding.acknowledge(last,on:a))
        XCTAssertThrowsError(try binding.acknowledge(UUID(),on:b))
        try binding.acknowledge(last,on:b)
        try binding.requireCurrent(last,on:b)
        XCTAssertEqual(binding.replaced,1)
        XCTAssertEqual(binding.continued,1)
    }

    func testCommandRequiresProgressBeforeSteering() throws {
        let a = UUID(), b = UUID(), c = UUID(), id = UUID()
        var binding = GlideGenerationBinding(initial:a)
        try binding.acknowledge(a,on:id)
        XCTAssertEqual(try binding.commandTiming(a,on:id).path,.initial)
        try binding.submit(b)
        XCTAssertThrowsError(try binding.fragment(a,on:id))
        try binding.acknowledge(b,on:id)
        try binding.fragment(b,on:id)
        XCTAssertEqual(binding.continued,1)
        XCTAssertEqual(try binding.commandTiming(b,on:id).path,.beforeOutput)
        try binding.submit(c)
        XCTAssertThrowsError(try binding.commandTiming(c,on:id))
        try binding.acknowledge(c,on:id)
        let timing = try binding.commandTiming(c,on:id)
        XCTAssertEqual(timing.path,.continued)
        XCTAssertLessThanOrEqual(try XCTUnwrap(timing.firstFragment),timing.latestSubmission)
        XCTAssertLessThanOrEqual(timing.latestSubmission,timing.latestAcknowledgment)
        XCTAssertLessThanOrEqual(timing.latestAcknowledgment,timing.command)
    }

    func testLaterContinuationCannotHideReplacement() throws {
        let a = UUID(), b = UUID(), c = UUID(), id = UUID(), replacement = UUID()
        var binding = GlideGenerationBinding(initial:a)
        try binding.acknowledge(a,on:id)
        try binding.fragment(a,on:id)
        try binding.submit(b)
        try binding.acknowledge(b,on:replacement)
        try binding.fragment(b,on:replacement)
        try binding.submit(c)
        try binding.acknowledge(c,on:replacement)
        XCTAssertEqual(binding.continued,1)
        XCTAssertEqual(try binding.commandTiming(c,on:replacement).path,.replaced)
    }
}
