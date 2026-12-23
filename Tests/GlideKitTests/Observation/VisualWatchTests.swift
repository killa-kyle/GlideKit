import AppKit
import XCTest
import GlideKit

final class VisualWatchTests:XCTestCase {
    @MainActor func testIndependentConfirmationAndRetirement() async throws {
        func image(_ value:CGFloat) throws -> CGImage {
            let ctx = try XCTUnwrap(CGContext(data:nil,width:64,height:64,bitsPerComponent:8,
                bytesPerRow:256,space:CGColorSpaceCreateDeviceRGB(),
                bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.setFillColor(gray:value,alpha:1)
            ctx.fill(CGRect(x:0,y:0,width:64,height:64))
            return try XCTUnwrap(ctx.makeImage())
        }
        func encode(_ image:CGImage) throws -> Data {
            try XCTUnwrap(NSBitmapImageRep(cgImage:image).representation(using:.jpeg,properties:[:]))
        }
        let dark = try image(0), light = try image(1)
        let baseline = try encode(dark), replacement = try encode(light)
        let bright = try encode(light)
        let probe = GlideVisualWatch(jpeg: baseline, valid: { true }, confirm: { bright }, changed: {})
        let detected = await probe.changedSinceCapture()
        XCTAssertEqual(detected, true)
        probe.stop()
        let retired = await probe.changedSinceCapture()
        XCTAssertNil(retired)
        var checks = 0, signals = 0
        let watch = GlideVisualWatch(jpeg:baseline,valid:{true},confirm:{
            checks += 1
            return checks == 1 ? baseline : replacement
        },changed:{signals += 1})
        defer {watch.stop()}
        // A stable stream can be offset from the initial still.
        let offset = try image(0.3)
        watch.offer(offset)
        watch.offer(offset)
        try await Task.sleep(for:.milliseconds(250))
        XCTAssertEqual(checks,0)
        watch.offer(light)
        for _ in 0..<100 where checks == 0 {try await Task.sleep(for:.milliseconds(20))}
        XCTAssertEqual(checks,1)
        XCTAssertEqual(signals,0)
        watch.offer(light)
        for _ in 0..<100 where signals == 0 {try await Task.sleep(for:.milliseconds(20))}
        XCTAssertEqual(signals,1)
        watch.offer(light)
        try await Task.sleep(for:.milliseconds(200))
        XCTAssertEqual(checks,2)
        XCTAssertEqual(signals,1)
    }
}

extension VisualWatchTests {
    @MainActor func testInitialGapAndRevocation() async throws {
        func image(_ value:CGFloat) throws -> CGImage {
            let ctx = try XCTUnwrap(CGContext(data:nil,width:64,height:64,bitsPerComponent:8,
                bytesPerRow:256,space:CGColorSpaceCreateDeviceRGB(),
                bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.setFillColor(gray:value,alpha:1)
            ctx.fill(CGRect(x:0,y:0,width:64,height:64))
            return try XCTUnwrap(ctx.makeImage())
        }
        func encode(_ image:CGImage) throws -> Data {
            try XCTUnwrap(NSBitmapImageRep(cgImage:image).representation(using:.jpeg,properties:[:]))
        }
        let dark = try image(0), light = try image(1)
        let baseline = try encode(dark), replacement = try encode(light)
        var signals = 0
        var authorized = true
        let watch = GlideVisualWatch(jpeg: baseline, valid: { authorized },
            confirm: { replacement }, changed: { signals += 1 })
        watch.offer(light, checkInitial: true)
        for _ in 0..<60 where signals == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(signals, 1)
        let second = GlideVisualWatch(jpeg: baseline, valid: { authorized },
            confirm: { replacement }, changed: { signals += 1 })
        second.offer(light, checkInitial: true)
        authorized = false
        try await Task.sleep(for: .milliseconds(230))
        XCTAssertEqual(signals, 1)
        second.stop()
    }
}
