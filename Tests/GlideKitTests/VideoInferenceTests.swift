import XCTest
import Vision
@testable import GlideKit

final class VideoInferenceTests:XCTestCase {
    typealias Video = GlideVideoInference
    private let a = Video.Unit(decision:UUID().uuidString,evidence:UUID().uuidString,code:"12345678",text:"A",images:[])
    private let b = Video.Unit(decision:UUID().uuidString,evidence:UUID().uuidString,code:"23456789",text:"B",images:[])

    func testChangedFrameInSameResponse() throws {
        var out = Video.Output()
        let first = try out.consume(#"{"seen":"12345678"}"#,response:"r",unit:a)
        XCTAssertEqual(first.count,1)
        out.invalidate()
        XCTAssertTrue(try out.consume(#"{"frame":"12345678","command":{}}"#,response:"r",unit:b).isEmpty)
        XCTAssertTrue(try out.consume(#"{"frame":"23456789","command":"#,response:"r",unit:b).isEmpty)
        let next = try out.consume("{}}",response:"r",unit:b)
        XCTAssertEqual(next.count,2)
        let parsed = try (first + next).map {try XCTUnwrap(JSONSerialization.jsonObject(with:$0) as? [String:Any])}
        XCTAssertEqual(Set(parsed.compactMap {$0["generation"] as? String}).count,1)
        XCTAssertEqual(parsed.last?["evidence"] as? String,b.evidence)
        XCTAssertTrue(try out.consume(#"{"frame":"23456789","command":{}}"#,response:"r",unit:b).isEmpty)
    }

    func testCannotSpliceAcrossResponses() throws {
        var out = Video.Output()
        _ = try out.consume(#"{"frame":"12345678","command":"#,response:"a",unit:a)
        XCTAssertTrue(try out.consume("{}}\n",response:"b",unit:a).isEmpty)
        _ = try out.consume(#"{"seen":"12345678"}"#,response:"b",unit:a)
        out.listen()
        XCTAssertTrue(try out.consume(#"{"frame":"12345678","command":{}}"#,response:"c",unit:a).isEmpty)
    }

    func testVideoInput() throws {
        let data = try Video.input([a,b])
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
        let input = try XCTUnwrap(envelope["input"] as? [String:Any])
        XCTAssertEqual(Data(base64Encoded:try XCTUnwrap(input["audio"] as? String)),Data(count:64000))
        let frames = try XCTUnwrap(input["video_frames"] as? [String])
        XCTAssertEqual(frames.count,2)
        XCTAssertNotEqual(frames.first,frames.last)
        for (frame,code) in zip(frames,[a.code,b.code]) {
            let jpeg = try XCTUnwrap(Data(base64Encoded:frame))
            let read = VNRecognizeTextRequest()
            read.usesLanguageCorrection = false
            try VNImageRequestHandler(data:jpeg).perform([read])
            let words = (read.results ?? []).compactMap {$0.topCandidates(1).first?.string}
            XCTAssertTrue(words.joined().contains(code),words.description)
        }
    }
}
