import XCTest
@testable import GlideOpenAI

final class SubmissionModelTests: XCTestCase {
    func testOnlyExplicitCorrectionRouteChangesModel() async {
        for override in [nil, "", "  ", "secondary"] as [String?] {
            let provider = GlideResponsesProvider(config: .init(model: "primary", steeringModel: override, tokenProvider: { "" }))
            let start = await provider.submissionModel
            XCTAssertEqual(start, "primary")
            await provider.beginSubmission(steering: true)
            let correction = await provider.submissionModel
            XCTAssertEqual(correction, override == "secondary" ? "secondary" : "primary")
            await provider.beginSubmission(steering: false)
            let followup = await provider.submissionModel
            XCTAssertEqual(followup, "primary")
        }
    }
}
