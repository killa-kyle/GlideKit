import XCTest
import ImageIO
import UniformTypeIdentifiers
import GlideHarness

final class RasterEvidenceTests: XCTestCase {
    func testOrientationAndAmbiguity() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        func sample(_ orientation: Int, blank: Bool = false) throws -> GlideRasterEvidence {
            let c = try XCTUnwrap(CGContext(data: nil, width: 80, height: 64, bitsPerComponent: 8,
                bytesPerRow: 80, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
            if !blank {
                c.setFillColor(gray: 1, alpha: 1)
                c.fill(CGRect(x: 0,y: 0,width: 25,height: 17))
            }
            let dst = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, UTType.tiff.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(dst, try XCTUnwrap(c.makeImage()), [kCGImagePropertyOrientation: orientation] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(dst))
            let id = try GlideFileDelivery(createdFile: file).fileIdentity
            return try XCTUnwrap(GlideRasterEvidence(file: file, identity: id))
        }
        let base = try sample(1)
        let id = try GlideFileDelivery(createdFile: file).fileIdentity
        let reread = try XCTUnwrap(GlideRasterEvidence(file: file, identity: id))
        XCTAssertEqual(reread.orientation(from: base), "unchanged orientation")
        let other = file.appendingPathExtension("replacement")
        defer { try? FileManager.default.removeItem(at: other) }
        try FileManager.default.moveItem(at: file, to: other)
        try FileManager.default.copyItem(at: other, to: file)
        XCTAssertNil(GlideRasterEvidence(file: file, identity: id))
        XCTAssertEqual(try sample(6).orientation(from: base), "90° clockwise")
        XCTAssertEqual(try sample(8).orientation(from: base), "90° counterclockwise")
        XCTAssertEqual(try sample(3).orientation(from: base), "180°")
        XCTAssertEqual(try sample(2).orientation(from: base), "horizontal mirror")
        let blank = try sample(1, blank: true)
        XCTAssertNil(blank.orientation(from: blank))
        XCTAssertNil(blank.orientation(from: base))
    }
}
