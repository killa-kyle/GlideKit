import XCTest
@testable import GlideCore

final class ResponseUsageTests:XCTestCase {
    func testTokensDoNotImplyCredits() {
        let usage = GlideResponseUsage(response:["usage":[
            "input_tokens":41,"output_tokens":4,"total_tokens":45,
            "input_tokens_details":["cached_tokens":12],
            "output_tokens_details":["reasoning_tokens":0]
        ] as [String:Any]])
        XCTAssertEqual(usage.estimatePerMillion(input:2.5,cached:0.25,output:12.5),Decimal(string:"0.0001255"))
        XCTAssertEqual(usage.inputTokens,41)
        XCTAssertEqual(usage.cachedInputTokens,12)
        XCTAssertEqual(usage.reasoningTokens,0)
        XCTAssertEqual(usage.outputTokens,4)
        XCTAssertEqual(usage.totalTokens,45)
        XCTAssertNil(usage.cost)
        XCTAssertNil(usage.credits)
        XCTAssertNil(usage.remainingCredits)
    }
    func testUnknownAndZeroAreDistinct() {
        let usage = GlideResponseUsage(response:["usage":[
            "input_tokens":true,"output_tokens":-3,"total_tokens":1.5,
            "cost":0,"credits":0.25,"remaining_credits":false
        ] as [String:Any]])
        XCTAssertNil(usage.estimatePerMillion(input:1,cached:1,output:1))
        XCTAssertNil(usage.inputTokens)
        XCTAssertNil(usage.outputTokens)
        XCTAssertNil(usage.totalTokens)
        XCTAssertEqual(usage.cost,0)
        XCTAssertEqual(usage.credits,Decimal(string:"0.25"))
        XCTAssertNil(usage.remainingCredits)
    }
}
