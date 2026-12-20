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

    /// Classifies an image difference. The caller must separately verify
    /// focus, text, selection, window identity and a disjoint gesture path.
    public func isBlinkRegion(_ difference:CGRect,in bounds:CGRect,jpegSize:CGSize) -> Bool {
        guard jpegSize.width > 0, jpegSize.height > 0, bounds.contains(screen),
              !difference.isEmpty, bounds.contains(difference) else {return false}
        return blink.insetBy(dx:-16*bounds.width/jpegSize.width,
                             dy:-16*bounds.height/jpegSize.height).contains(difference)
    }

    // Hash uncompressed pixels outside the narrow caret, avoiding JPEG block noise.
    func fingerprint(_ image:CGImage, in window:CGRect) -> Data? {
        GlideReadbackPixels.digest(image,in:window,excluding:[blink])
    }

    fileprivate var blink:CGRect {screen.insetBy(dx:-2,dy:-1)}
}

/// Local equality evidence for replies only. Callers still validate the
/// window, editor selection, AX content and overlays. Never authorize input
/// from this relaxed comparison.
public struct GlideReadbackPixels:Equatable,Sendable {
    private let controls:[CGRect]
    private let size:CGSize
    private let digest:Data

    @MainActor fileprivate static func buttons(in bounds:CGRect,window:AXUIElement) -> [CGRect]? {
        var controls = [CGRect]()
        for key in [kAXCloseButtonAttribute,kAXMinimizeButtonAttribute,kAXZoomButtonAttribute] {
            guard let value = GlideAccessibility.attribute(window,key), CFGetTypeID(value) == AXUIElementGetTypeID(),
                  let rect = GlideAccessibility.bounds(of:value as! AXUIElement), !rect.isEmpty,
                  rect.width <= 24, rect.height <= 24, rect.maxY-bounds.minY <= 64,
                  bounds.contains(rect) else {return nil}
            controls.append(rect)
        }
        return controls
    }

    @MainActor static func capture(_ image:CGImage,in bounds:CGRect,window:AXUIElement,caret:GlideCaret) -> Self? {
        guard let controls = buttons(in:bounds,window:window) else {return nil}
        // Match the existing 16 image-pixel allowance for titlebar paint.
        // Keep the caret separate so text between it and the buttons counts.
        let buttons = controls.reduce(CGRect.null) {$0.union($1)}
        guard buttons.width <= 96, buttons.height <= 32 else {return nil}
        let paint = buttons.insetBy(dx:-16 * bounds.width / CGFloat(image.width),
                                    dy:-16 * bounds.height / CGFloat(image.height)).intersection(bounds)
        guard let digest = digest(image,in:bounds,excluding:[paint,caret.blink]) else {return nil}
        return Self(controls:controls,size:CGSize(width:image.width,height:image.height),digest:digest)
    }

    static func digest(_ image:CGImage,in window:CGRect,excluding rects:[CGRect]) -> Data? {
        guard image.bitsPerPixel == 32, image.bitsPerComponent == 8, !window.isEmpty,
              let data = image.dataProvider?.data, let pixels = CFDataGetBytePtr(data),
              CFDataGetLength(data) >= image.height * image.bytesPerRow else {return nil}
        let stride = image.bytesPerRow
        let scale = CGAffineTransform(scaleX:CGFloat(image.width)/window.width,y:CGFloat(image.height)/window.height)
        var spans = [Range<Int>]()
        for rect in rects {
            guard window.contains(rect), !rect.isEmpty else {return nil}
            let box = rect.offsetBy(dx:-window.minX,dy:-window.minY).applying(scale).integral
            guard box.minX >= 0, box.minY >= 0, box.maxX <= CGFloat(image.width), box.maxY <= CGFloat(image.height) else {return nil}
            for y in Int(box.minY)..<Int(box.maxY) {
                let offset = y * stride
                spans.append((offset + Int(box.minX)*4)..<(offset + Int(box.maxX)*4))
            }
        }
        var hash = SHA256()
        var start = 0
        for span in spans.sorted(by:{$0.lowerBound < $1.lowerBound}) {
            if span.lowerBound > start {
                hash.update(bufferPointer:UnsafeRawBufferPointer(start:pixels+start,count:span.lowerBound-start))
            }
            start = max(start,span.upperBound)
        }
        hash.update(bufferPointer:UnsafeRawBufferPointer(start:pixels+start,count:image.height*stride-start))
        return Data(hash.finalize())
    }
}

/// Local evidence for named controls outside native window buttons. No
/// caret, text or lossy JPEG tolerance. Both captures must use the same
/// geometry. The host still verifies focus, identity and live AX targets.
public struct GlideWindowContent:Sendable {
    private let bounds:CGRect
    private let controls:[CGRect]
    private let size:CGSize
    private let paint:CGRect
    private let digest:Data

    @MainActor static func capture(_ image:CGImage,in bounds:CGRect,window:AXUIElement) -> Self? {
        guard let controls = GlideReadbackPixels.buttons(in:bounds,window:window) else {return nil}
        return Self(image,in:bounds,buttons:controls)
    }

    init?(_ image:CGImage,in bounds:CGRect,buttons:[CGRect]) {
        guard buttons.count == 3, buttons.allSatisfy({ rect in
            !rect.isEmpty && bounds.contains(rect) && rect.width <= 24 && rect.height <= 24 &&
            rect.maxY - bounds.minY <= 64 && buttons.filter({$0.intersects(rect)}).count == 1
        }) else {return nil}
        let strip = buttons.reduce(CGRect.null) {$0.union($1)}
        guard strip.width <= 96, strip.height <= 32 else {return nil}
        let paint = strip.insetBy(dx:-2,dy:-2).intersection(bounds)
        guard let digest = GlideReadbackPixels.digest(image,in:bounds,excluding:[paint]) else {return nil}
        self.bounds = bounds
        self.controls = buttons
        self.paint = paint
        self.size = CGSize(width:image.width,height:image.height)
        self.digest = digest
    }

    /// All rectangles are in screen points, including on secondary displays.
    public func matches(_ fresh:Self,targets:[CGRect]) -> Bool {
        bounds == fresh.bounds && controls == fresh.controls && size == fresh.size &&
        digest == fresh.digest && !targets.isEmpty && targets.allSatisfy {
            !$0.isEmpty && bounds.contains($0) && !$0.intersects(paint)
        }
    }
}
