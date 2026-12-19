import XCTest
import AppKit
import GlideKit

final class AnnotationCanvasTests:XCTestCase {
    @MainActor func testDrawingAndClearing() async throws {
        let canvas = GlideAnnotationCanvas()
        let kinds:[GlideCommandKind] = [.box,.fill,.rect,.line,.circle,.arc,.polyline,.label,.platter,.ink]
        let marks = try kinds.map { kind in
            try GlideAnnotationCanvas.Mark(kind,points:kind == .label ? [.zero] : [CGPoint(x:30,y:30),CGPoint(x:48,y:48)],text:"A")
        }
        let results = try await GlideExecutionRuntime().submit(marks) { mark,_,ticket in
            try ticket.check()
            canvas.apply(mark)
        }
        XCTAssertEqual(results.map(\.kind),kinds.map(Optional.some))
        XCTAssertFalse(results.contains(where: \.inputIssued))
        XCTAssertEqual(canvas.marks.count,kinds.count)
        canvas.apply(try .init(.clearAnnotations))
        XCTAssertTrue(canvas.marks.isEmpty)
        XCTAssertThrowsError(try GlideAnnotationCanvas.Mark(.click))
        XCTAssertThrowsError(try GlideAnnotationCanvas.Mark(.line,points:[.zero]))
    }
}
