import XCTest
import Vision
@testable import GlideCore

final class VideoInferenceTests:XCTestCase {
    typealias Video = GlideVideoInference
    private let a = Video.Unit(decision:UUID().uuidString,evidence:UUID().uuidString,receipt:false,text:"Original screen",images:[])
    private var b:Video.Unit {Video.Unit(decision:a.decision,evidence:second,receipt:false,text:"Updated screen",images:[])}
    private let second = UUID().uuidString
    private let x = UUID(), y = UUID(), z = UUID()

    func testUpdateContinuesOneResponseAndDropsLateOutput() throws {
        var out = Video.Output()
        out.sent(x,evidence:a.evidence)
        let first = try out.receive(input:x,kind:"text",response:"r",text:#"{"command":"#,active:a)
        XCTAssertEqual(first.count,2)
        out.invalidate()
        XCTAssertTrue(try out.receive(input:x,kind:"text",response:"r",text:#"{"command":"old"}"#,active:b).isEmpty)
        out.sent(y,evidence:b.evidence)
        let next = try out.receive(input:y,kind:"text",response:"r",text:"tail}\n{\"command\":",active:b)
        XCTAssertEqual(next.count,2)
        XCTAssertTrue(try out.receive(input:x,kind:"listen",response:"r",text:nil,active:b).isEmpty)
        out.sent(z,evidence:b.evidence)
        let last = try out.receive(input:z,kind:"text",response:"r",text:"\"current\"}",active:b)
        XCTAssertEqual(last.count,2)
        let parsed = try (first + next + last).map {try XCTUnwrap(JSONSerialization.jsonObject(with:$0) as? [String:Any])}
        XCTAssertEqual(Set(parsed.compactMap {$0["generation"] as? String}).count,1)
        XCTAssertEqual(parsed.compactMap {$0["sequence"] as? Int},[0,0,1])
        XCTAssertEqual(parsed.last?["evidence"] as? String,b.evidence)
        XCTAssertEqual((parsed.last?["command"] as? [String:String])?["command"],"current")
        XCTAssertTrue(try out.receive(input:z,kind:"text",response:"r",text:#"{"command":"again"}"#,active:b).isEmpty)
    }

    func testCannotSpliceAcrossResponsesOrUseUnknownInputs() throws {
        var out = Video.Output()
        XCTAssertThrowsError(try out.receive(input:x,kind:"text",response:"a",text:"{}",active:a))
        out.sent(x,evidence:a.evidence)
        _ = try out.receive(input:x,kind:"text",response:"a",text:#"{"command":"#,active:a)
        _ = try out.receive(input:x,kind:"listen",response:"a",text:nil,active:a)
        out.sent(y,evidence:a.evidence)
        XCTAssertThrowsError(try out.receive(input:y,kind:"text",response:"b",text:"\"wrong\"}",active:a))
    }

    func testListenEndsContinuity() throws {
        var out = Video.Output()
        out.sent(x,evidence:a.evidence)
        let first = try out.receive(input:x,kind:"text",response:"r",text:"{",active:a)
        out.invalidate()
        _ = try out.receive(input:x,kind:"listen",response:"r",text:nil,active:b)
        out.sent(y,evidence:b.evidence)
        let next = try out.receive(input:y,kind:"text",response:"new",text:"{",active:b)
        let stamps = try [first,next].map { records -> String in
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with:XCTUnwrap(records.first)) as? [String:String])
            return try XCTUnwrap(obj["generation"])
        }
        XCTAssertNotEqual(stamps.first,stamps.last)
    }

    func testVideoInput() throws {
        let data = try Video.input([a,b],id:x)
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
        let input = try XCTUnwrap(envelope["input"] as? [String:Any])
        XCTAssertEqual(input["input_id"] as? String,x.uuidString)
        XCTAssertEqual(Data(base64Encoded:try XCTUnwrap(input["audio"] as? String)),Data(count:64000))
        let frames = try XCTUnwrap(input["video_frames"] as? [String])
        XCTAssertEqual(frames.count,2)
        for (frame,label) in zip(frames,[a.text,b.text]) {
            let jpeg = try XCTUnwrap(Data(base64Encoded:frame))
            let read = VNRecognizeTextRequest()
            read.usesLanguageCorrection = false
            try VNImageRequestHandler(data:jpeg).perform([read])
            let words = (read.results ?? []).compactMap {$0.topCandidates(1).first?.string}
            XCTAssertTrue(words.joined().contains(label),words.description)
        }
    }
}
