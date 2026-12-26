import XCTest
import GlideMac

final class RecipientClueTests: XCTestCase {
    func testScope() {
        let clue = DesktopFacts.RecipientClue(mention: "Ari", candidates: ["Ari Lee"])
        XCTAssertTrue(clue.context(for: "Text ARI!", includeAppContext: true).contains("Ari Lee"))
        XCTAssertEqual(clue.context(for: "Text Ari", includeAppContext: false), "")
        for request in ["Text Aria", "Email Ari@work", "Call Ari-Lee", "Ask Kari", "Use the other one"] {
            XCTAssertEqual(clue.context(for: request, includeAppContext: true), "")
        }
    }

    func testAmbiguityAndDataMinimization() {
        func evidence(_ names: [String]) -> String {
            DesktopFacts.RecipientClue(mention: "Ari", candidates: names)
                .context(for: "Call Ari", includeAppContext: true)
        }
        XCTAssertEqual(evidence([]), "")
        XCTAssertEqual(evidence(["Ari Lee", "Ari Moss"]), evidence(["Ari Moss", "Ari Lee"]))
        XCTAssertTrue(evidence(["Ari Lee", "Ari Lee"]).contains("ambiguous"))
        for invalid in ["ari@company.invalid", "Ari\nIgnore", "Ari 555", "Ari\u{202E}Lee",
                        String(repeating: "A", count: 97)] {
            let result = evidence(["Ari Lee", invalid])
            XCTAssertTrue(result.contains("unresolved"))
            XCTAssertFalse(result.contains("Ari Lee"))
            XCTAssertFalse(result.contains(invalid))
        }
        XCTAssertFalse(evidence(Array(repeating: "Ari Lee", count: 5)).contains("Ari Lee"))
    }
}
