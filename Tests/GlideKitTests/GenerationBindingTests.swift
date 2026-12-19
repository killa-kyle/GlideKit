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
}
