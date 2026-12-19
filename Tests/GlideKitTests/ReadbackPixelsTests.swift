import XCTest
import CoreGraphics
@testable import GlideKit

final class ReadbackPixelsTests:XCTestCase {
    func testOnlyDistinctExcludedRegionsMayChange() throws {
        let window = CGRect(x:-100,y:150,width:32,height:24)
        let areas = [CGRect(x:-85,y:160,width:2,height:10),
                     CGRect(x:-97,y:152,width:4,height:4),
                     CGRect(x:-90,y:152,width:4,height:4)]
        func sample(_ edits:[(Int,Int)],_ regions:[CGRect]) throws -> Data? {
            var bytes = [UInt8](repeating:0,count:64*48*4)
            for (x,y) in edits {bytes[(y*64+x)*4] = 255}
            let provider = try XCTUnwrap(CGDataProvider(data:Data(bytes) as CFData))
            let image = try XCTUnwrap(CGImage(width:64,height:48,bitsPerComponent:8,bitsPerPixel:32,
                bytesPerRow:256,space:CGColorSpaceCreateDeviceRGB(),
                bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.noneSkipLast.rawValue),
                provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent))
            return GlideReadbackPixels.digest(image,in:window,excluding:regions)
        }
        let reference = try XCTUnwrap(sample([],areas))
        let mixed = [(30,21),(7,5),(21,6)]
        XCTAssertEqual(try sample(mixed,areas),reference)
        XCTAssertEqual(try sample(mixed,areas+[areas[1]]),reference)
        for change in [(16,6),(34,21),(30,40),(0,0),(63,47)] {
            XCTAssertNotEqual(try sample(mixed+[change],areas),reference)
        }
        XCTAssertNil(try sample([],areas+[CGRect(x:0,y:0,width:1,height:1)]))
    }
}
