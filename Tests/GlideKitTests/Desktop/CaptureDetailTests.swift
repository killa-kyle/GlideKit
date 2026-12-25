import AppKit
import XCTest
@testable import GlideCore

final class CaptureDetailTests: XCTestCase {
    func testReadableDetailPreservesWideTextAndCapsCost() {
        typealias Detail = GlideWindowCapture.Detail
        let wide = CGRect(x:0,y:0,width:1858,height:1057)
        XCTAssertEqual(Detail.readable.dimension(wide.height),1056)
        XCTAssertEqual(Detail.readable.dimension(wide.width),1858)
        XCTAssertEqual(Detail.preview.dimension(wide.height),1057)
        XCTAssertEqual(Detail.readable.dimension(1),1)
        let compact = CGRect(x:0,y:0,width:800,height:600)
        XCTAssertEqual(Detail.readable.scale(for:wide,native:2),1)
        XCTAssertEqual(Detail.preview.scale(for:wide,native:2),1280.0/1858)
        XCTAssertEqual(Detail.readable.scale(for:compact,native:2),Detail.preview.scale(for:compact,native:2))
        XCTAssertEqual(Detail.readable.scale(for:compact,native:1),1)
        XCTAssertEqual(Detail.readable.scale(for:CGRect(x:0,y:0,width:900,height:3840),native:2),0.5)
    }

    func testJPEGHasStableAlphaAndRetainsContentChanges() throws {
        func encode(_ alpha:UInt8,_ red:UInt8) throws -> Data {
            let pixel:[UInt8] = [16,32,red,alpha]
            let data = Data(Array(repeating:pixel,count:32*32).joined())
            let provider = try XCTUnwrap(CGDataProvider(data:data as CFData))
            let info = CGBitmapInfo.byteOrder32Little.union(.init(rawValue:CGImageAlphaInfo.premultipliedFirst.rawValue))
            let image = try XCTUnwrap(CGImage(width:32,height:32,bitsPerComponent:8,bitsPerPixel:32,
                bytesPerRow:128,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:info,provider:provider,
                decode:nil,shouldInterpolate:false,intent:.defaultIntent))
            let output = GlideWindowCapture.opaqueJPEGSource(image)
            XCTAssertEqual(output.alphaInfo,.noneSkipFirst)
            return try XCTUnwrap(NSBitmapImageRep(cgImage:output).representation(using:.jpeg,properties:[.compressionFactor:0.8]))
        }
        XCTAssertEqual(try encode(253,150),try encode(255,150))
        XCTAssertNotEqual(try encode(253,150),try encode(253,80))
    }
}
