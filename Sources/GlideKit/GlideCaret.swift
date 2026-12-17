import AppKit
import CryptoKit

/// Local comparison only. Neither the field identity nor its insertion index
/// is encoded into the image or a receipt.
public struct GlideCaret: Equatable {
    private let field:AXUIElement
    private let location:CFIndex
    private let screen:CGRect

    public static func focused(in app:AXUIElement, window:AXUIElement) -> Self? {
        guard let raw = GlideAccessibility.attribute(app,kAXFocusedUIElementAttribute),
              CFGetTypeID(raw) == AXUIElementGetTypeID() else {return nil}
        let field = raw as! AXUIElement
        guard let parent = GlideAccessibility.attribute(field,kAXWindowAttribute), CFEqual(parent,window),
              let role = GlideAccessibility.attribute(field,kAXRoleAttribute) as? String,
              role == "AXTextArea" || role == "AXTextField",
              GlideAccessibility.attribute(field,kAXSubroleAttribute) as? String != "AXSecureTextField",
              let value = GlideAccessibility.attribute(field,kAXSelectedTextRangeAttribute),
              CFGetTypeID(value) == AXValueGetTypeID() else {return nil}
        var range = CFRange()
        var bounds:CFTypeRef?
        var rect = CGRect.zero
        guard AXValueGetValue(value as! AXValue,.cfRange,&range), range.length == 0, range.location >= 0,
              AXUIElementCopyParameterizedAttributeValue(field,kAXBoundsForRangeParameterizedAttribute as CFString,
                                                         value,&bounds) == .success,
              let bounds, CFGetTypeID(bounds) == AXValueGetTypeID(),
              AXValueGetValue(bounds as! AXValue,.cgRect,&rect),
              rect.width <= 2, rect.height >= 5, rect.height <= 64,
              let windowBounds = GlideAccessibility.bounds(of:window),
              windowBounds.contains(rect.insetBy(dx:-1,dy:-1)) else {return nil}
        guard let editor = GlideAccessibility.bounds(of:field), editor.width > 0 else {return nil}
        // Some editors expose a first-line insertion range immediately above
        // the text area. Only normalize a range abutting its top edge.
        if rect.midY < editor.minY, abs(rect.maxY-editor.minY) <= 1 {
            rect.origin.y = editor.minY
        }
        guard editor.contains(CGPoint(x:rect.midX,y:rect.midY)) else {return nil}
        return Self(field:field,location:range.location,screen:rect)
    }

    public static func == (a:Self,b:Self) -> Bool {
        CFEqual(a.field,b.field) && a.location == b.location && a.screen == b.screen
    }

    // Hash uncompressed pixels outside the narrow caret, avoiding JPEG block noise.
    func fingerprint(_ image:CGImage, in window:CGRect) -> Data? {
        guard image.bitsPerPixel == 32, image.bitsPerComponent == 8,
              let data = image.dataProvider?.data, let pixels = CFDataGetBytePtr(data),
              CFDataGetLength(data) >= image.height * image.bytesPerRow else {return nil}
        let rect = screen.insetBy(dx:-2,dy:-1)
        guard window.contains(rect) else {return nil}
        let box = rect.offsetBy(dx:-window.minX,dy:-window.minY)
            .applying(CGAffineTransform(scaleX:CGFloat(image.width)/window.width,
                                        y:CGFloat(image.height)/window.height)).integral
        guard box.minX >= 0, box.minY >= 0, box.maxX <= CGFloat(image.width), box.maxY <= CGFloat(image.height) else {return nil}
        var hash = SHA256()
        let stride = image.bytesPerRow
        var start = 0
        for y in Int(box.minY)..<Int(box.maxY) {
            let end = y * stride + Int(box.minX)*4
            hash.update(bufferPointer:UnsafeRawBufferPointer(start:pixels+start,count:end-start))
            start = y * stride + Int(box.maxX)*4
        }
        hash.update(bufferPointer:UnsafeRawBufferPointer(start:pixels+start,count:image.height*stride-start))
        return Data(hash.finalize())
    }
}
