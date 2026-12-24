import Foundation
import Darwin
import ImageIO
import CoreGraphics

/// Local-only, low-resolution evidence for an already authorized single-frame
/// raster. The sample never leaves the host. A match describes orientation,
/// not exact equality or the user's intended outcome.
public struct GlideRasterEvidence: Sendable {
    private static let side = 32
    private let samples: [UInt8]
    private let width: Int
    private let height: Int

    public init?(file: URL, identity: GlideFileDelivery.FileIdentity) {
        guard file.isFileURL else { return nil }
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        defer { try? handle.close() }
        var info = stat(), end = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              GlideFileDelivery.FileIdentity(info) == identity,
              info.st_size > 0, info.st_size <= 16 * 1024 * 1024,
              let data = try? handle.read(upToCount: Int(info.st_size)), data.count == info.st_size,
              fstat(fd, &end) == 0, end.st_size == info.st_size,
              end.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              end.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString:Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int,
              (1...16384).contains(w), (1...16384).contains(h), w*h <= 24000000 else { return nil }
        let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
        guard (1...8).contains(orientation) else { return nil }
        width = orientation >= 5 ? h : w
        height = orientation >= 5 ? w : h
        let options: [CFString:Any] = [kCGImageSourceCreateThumbnailFromImageAlways:true,
            kCGImageSourceCreateThumbnailWithTransform:true, kCGImageSourceThumbnailMaxPixelSize:128]
        let n = Self.side
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let ctx = CGContext(data:nil,width:n,height:n,bitsPerComponent:8,bytesPerRow:n,
                                  space:CGColorSpaceCreateDeviceGray(),bitmapInfo:0),
              let bytes = ctx.data else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in:CGRect(x:0,y:0,width:n,height:n))
        samples = Array(UnsafeBufferPointer(start:bytes.assumingMemoryBound(to:UInt8.self),count:n*n))
    }

    public func orientation(from original: Self) -> String? {
        let n = Self.side
        let names = ["unchanged orientation","90° clockwise","180°","90° counterclockwise",
                     "horizontal mirror","anti-diagonal reflection","vertical mirror","diagonal reflection"]
        var scores = [(Int,Int)]()
        for k in names.indices {
            let swap = k % 2 != 0
            guard width == (swap ? original.height : original.width),
                  height == (swap ? original.width : original.height) else { continue }
            var error = 0
            for y in 0..<n {
                for x in 0..<n {
                    var u = x, v = y
                    for _ in 0..<(k % 4) { (u,v) = (v,n-1-u) }
                    if k >= 4 { u = n-1-u }
                    error += abs(Int(samples[y*n+x]) - Int(original.samples[v*n+u]))
                }
            }
            scores.append((error,k))
        }
        scores.sort { $0.0 < $1.0 }
        guard scores.count > 1, scores[0].0 <= 3*n*n, scores[1].0 - scores[0].0 >= 4*n*n else { return nil }
        return names[scores[0].1]
    }
}
