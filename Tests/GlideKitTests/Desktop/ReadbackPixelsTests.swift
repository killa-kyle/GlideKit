import XCTest
import CoreGraphics
@testable import GlideCore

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

extension ReadbackPixelsTests {
    func testButtonPaintRequiresStableRawContentAndDisjointTargets() throws {
        let bounds = CGRect(x:-240,y:120,width:200,height:160)
        let buttons = [12,35,58].map { CGRect(x:-240+$0,y:132,width:16,height:16) }
        let target = CGRect(x:-210,y:206,width:40,height:40)
        func sample(_ points:[(Int,Int)],buttons:[CGRect]) throws -> GlideWindowContent? {
            var bytes = [UInt8](repeating:0,count:400*320*4)
            for (x,y) in points {bytes[(y*400+x)*4] = 1}
            let provider = try XCTUnwrap(CGDataProvider(data:Data(bytes) as CFData))
            let image = try XCTUnwrap(CGImage(width:400,height:320,bitsPerComponent:8,bitsPerPixel:32,
                bytesPerRow:1600,space:CGColorSpaceCreateDeviceRGB(),
                bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.noneSkipLast.rawValue),
                provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent))
            return GlideWindowContent(image,in:bounds,buttons:buttons)
        }
        let original = try XCTUnwrap(sample([],buttons:buttons))
        let repaint = try XCTUnwrap(sample([(20,20),(70,40),(151,59)],buttons:buttons))
        XCTAssertTrue(original.matches(repaint,targets:[target]))
        for targets in [[],[buttons[0]],[target,buttons[1]],[CGRect.zero],[target.offsetBy(dx:200,dy:0)]] {
            XCTAssertFalse(original.matches(repaint,targets:targets))
        }
        for point in [(19,20),(152,59),(70,60),(76,190),(399,319)] {
            let changed = try XCTUnwrap(sample([point],buttons:buttons))
            XCTAssertFalse(original.matches(changed,targets:[target]))
        }
        let shifted = try XCTUnwrap(sample([],buttons:buttons.map {$0.offsetBy(dx:1,dy:0)}))
        XCTAssertFalse(original.matches(shifted,targets:[target]))
        XCTAssertNil(try sample([],buttons:Array(buttons.prefix(2))))
        XCTAssertNil(try sample([],buttons:Array(repeating:buttons[0],count:3)))
        XCTAssertNil(try sample([],buttons:buttons.map {$0.offsetBy(dx:0,dy:60)}))
    }
}
