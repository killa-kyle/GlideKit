import AppKit
import ScreenCaptureKit

/// Read-only Accessibility helpers. The host chooses the app and eligible windows.
public enum GlideAccessibility {
    // Optional macOS bridge. With no mapping, callers must require unique geometry.
    private typealias WindowLookup = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private static let lookup = dlsym(UnsafeMutableRawPointer(bitPattern:-2),"_AXUIElementGetWindow")
        .map { unsafeBitCast($0,to:WindowLookup.self) }

    public static func windowID(for element:AXUIElement) -> CGWindowID? {
        var id:CGWindowID = 0
        guard lookup?(element,&id) == .success, id != 0 else {return nil}
        return id
    }

    // Messaging timeouts apply to individual AX references. Children do
    // not inherit the timeout of the application returned by the host.
    public static func boundRead(_ element: AXUIElement) {
        AXUIElementSetMessagingTimeout(element, 0.12)
    }

    public static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        boundRead(element)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value
    }

    /// Read related attributes in a single AX round trip. Missing attributes
    /// and AX errors fail the group so callers can use their normal slow path.
    public static func attributes(_ element: AXUIElement, _ keys: [String]) -> [AnyObject]? {
        boundRead(element)
        var raw: CFArray?
        guard !keys.isEmpty,
              AXUIElementCopyMultipleAttributeValues(element,keys as CFArray,
                  .stopOnError,&raw) == .success, let raw,
              CFArrayGetCount(raw) == keys.count else {return nil}
        let values = raw as [AnyObject]
        for value in values where CFGetTypeID(value) == AXValueGetTypeID() {
            if AXValueGetType(value as! AXValue) == .axError {return nil}
        }
        return values
    }

    /// Batch optional metadata on one element. Unsupported attributes are
    /// absent. A failed transport falls back to the original individual reads.
    /// Values are deliberately excluded until the secure-field check succeeds.
    public static func controlMetadata(_ element: AXUIElement) -> [String:AnyObject] {
        let keys = [kAXRoleAttribute,kAXSubroleAttribute,kAXEnabledAttribute,kAXTitleAttribute,
                    kAXDescriptionAttribute,kAXPlaceholderValueAttribute,kAXSelectedAttribute]
        return metadata(element,keys)
    }

    /// Discover peer views outside the active document without reading their
    /// contents. Some apps represent tabs as radio buttons in an opaque group.
    public static func windowNavigation(in window: AXUIElement, bounds: CGRect,
                                        imageSize: CGSize, budget: Duration = .milliseconds(100)) -> [String] {
        guard bounds.width > 0, bounds.height > 0 else { return [] }
        let deadline = ContinuousClock.now.advanced(by: budget)
        var queue = [(window, 0)]
        var cursor = 0
        var labels = [String]()
        while cursor < queue.count, labels.count < 16, ContinuousClock.now < deadline {
            let (node, depth) = queue[cursor]
            cursor += 1
            // Read structure together. Never request a text field’s value or
            // descend into the document or another window during this pass.
            let structure = metadata(node, [kAXRoleAttribute, kAXChildrenAttribute])
            guard let role = structure[kAXRoleAttribute] as? String else { continue }
            if ["AXRadioButton", "AXTab"].contains(role) {
                let info = metadata(node, [kAXTitleAttribute, kAXDescriptionAttribute,
                                           kAXSelectedAttribute, kAXEnabledAttribute, kAXValueAttribute])
                guard info[kAXEnabledAttribute] as? Bool != false,
                      let name = [kAXTitleAttribute, kAXDescriptionAttribute].compactMap({ info[$0] as? String })
                        .first(where: { !$0.isEmpty }),
                      let frame = self.bounds(of: node), frame.width > 2, frame.height > 2,
                      bounds.contains(CGPoint(x: frame.midX, y: frame.midY)) else { continue }
                let selected = info[kAXSelectedAttribute] as? Bool == true ||
                    (info[kAXValueAttribute] as? NSNumber)?.boolValue == true
                let x = Int(((frame.midX - bounds.minX) * imageSize.width / bounds.width).rounded())
                let y = Int(((frame.midY - bounds.minY) * imageSize.height / bounds.height).rounded())
                labels.append("\(role) \(String(reflecting: String(name.prefix(100)))) @ (\(x),\(y))" + (selected ? " [selected]" : ""))
                continue
            }
            guard depth < 4, queue.count < 56,
                  depth == 0 || ["AXTabGroup", "AXGroup", "AXOpaqueProviderGroup", "AXToolbar",
                                  "AXSplitGroup", "AXScrollArea"].contains(role),
                  let children = structure[kAXChildrenAttribute] as? [AXUIElement] else { continue }
            let next = children.prefix(56 - queue.count).map { ($0, depth + 1) }
            if role == "AXOpaqueProviderGroup" || role == "AXTabGroup" {
                queue.insert(contentsOf: next, at: cursor)
            } else {
                queue += next
            }
        }
        return labels
    }

    /// Preserve the label of a displayed value when moving between apps.
    /// Never read a parent field's contents or walk outside the selected window.
    public static func containerLabel(forStaticText element:AXUIElement, in window:AXUIElement) -> String? {
        guard let pair = attributes(element,[kAXRoleAttribute,kAXParentAttribute]),
              pair[0] as? String == "AXStaticText",
              CFGetTypeID(pair[1]) == AXUIElementGetTypeID() else {return nil}
        let parent = pair[1] as! AXUIElement
        let info = metadata(parent,[kAXWindowAttribute,kAXRoleAttribute,kAXDescriptionAttribute,kAXTitleAttribute])
        guard let owner = info[kAXWindowAttribute], CFEqual(owner,window),
              let role = info[kAXRoleAttribute] as? String, ["AXGroup","AXScrollArea"].contains(role) else {return nil}
        for key in [kAXDescriptionAttribute,kAXTitleAttribute] {
            guard let name = info[key] as? String, !name.isEmpty, name.utf8.count <= 96,
                  name.rangeOfCharacter(from:.controlCharacters) == nil else {continue}
            return name
        }
        return nil
    }

    /// Re-read static evidence without enumerating a large tree. A sample can
    /// invalidate an inference but cannot establish that the full view is stable.
    public static func staticEvidence(_ element:AXUIElement, in window:AXUIElement) -> String? {
        guard let identity = attributes(element,[kAXWindowAttribute,kAXRoleAttribute]),
              CFEqual(identity[0],window), identity[1] as? String == "AXStaticText",
              attribute(element,kAXSubroleAttribute) as? String != "AXSecureTextField",
              let text = attribute(element,kAXValueAttribute) as? String else {return nil}
        return text
    }

    /// Surface visible collection captions even if the main AX summary is
    /// truncated. A caption identifies a possible selection, never a saved file.
    public static func collectionCaptions(in window: AXUIElement, root: AXUIElement) -> [String] {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(100))
        var queue = [(window, false)]
        var captions = [String]()
        var index = 0
        while index < queue.count, captions.count < 12, ContinuousClock.now < deadline {
            let (node, inside) = queue[index]
            index += 1
            guard let role = attribute(node, kAXRoleAttribute) as? String else { continue }
            if inside, role == "AXStaticText" {
                var hit: AXUIElement?
                guard let rect = bounds(of: node), !rect.isEmpty,
                      AXUIElementCopyElementAtPosition(root, Float(rect.midX), Float(rect.midY), &hit) == .success,
                      let hit, CFEqual(hit, node), let text = staticEvidence(node, in: window),
                      !text.isEmpty, text.count <= 255 else { continue }
                captions.append(text)
                continue
            }
            guard ["AXWindow", "AXSplitGroup", "AXScrollArea", "AXGroup", "AXList"].contains(role),
                  queue.count < 192,
                  let children = attribute(node, kAXChildrenAttribute) as? [AXUIElement] else { continue }
            let collection = inside || (role == "AXList" && attribute(node, kAXSubroleAttribute) as? String == "AXCollectionList")
            for child in children.prefix(192 - queue.count) { queue.append((child, collection)) }
        }
        return captions
    }

    /// AppKit often reports the document's edit indicator on its close button.
    public static func editedState(of window: AXUIElement) -> Bool? {
        if let value = attribute(window, "AXDocumentEdited") as? Bool { return value }
        if let value = attribute(window, "AXEdited") as? Bool { return value }
        guard let close = attribute(window, kAXCloseButtonAttribute),
              CFGetTypeID(close) == AXUIElementGetTypeID() else { return nil }
        return attribute(close as! AXUIElement, "AXEdited") as? Bool
    }

    /// Keep presentation and fresh label resolution on the same row identity.
    public static func nativeRow(of element: AXUIElement) -> AXUIElement? {
        var node = element
        for _ in 0..<10 {
            guard let role = attribute(node, kAXRoleAttribute) as? String else { return nil }
            if role == "AXRow" { return node }
            guard ["AXGroup", "AXCell", "AXStaticText", "AXTextField", "AXCheckBox"].contains(role),
                  let parent = attribute(node, kAXParentAttribute),
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
            node = parent as! AXUIElement
        }
        return nil
    }

    public static func toggleLabel(_ element: AXUIElement, in window: AXUIElement) -> String? {
        guard attribute(element, kAXRoleAttribute) as? String == "AXCheckBox",
              let owner = attribute(element, kAXWindowAttribute), CFEqual(owner, window),
              nativeRow(of: element) != nil,
              let parent = attribute(element, kAXParentAttribute),
              CFGetTypeID(parent) == AXUIElementGetTypeID(),
              let context = attribute(parent as! AXUIElement, kAXDescriptionAttribute) as? String,
              !context.isEmpty else { return nil }
        let title = attribute(element, kAXTitleAttribute) as? String ?? ""
        let parts = [title, context].filter { !$0.isEmpty }
        let name = "Checkbox · " + parts.joined(separator: " · ")
        // The resolver still requires exactly one live match, including
        // when two long labels would share a displayed prefix.
        return name.count <= 80 ? name : String(name.prefix(79)) + "…"
    }

    /// One fresh AX request per candidate. Only static, non-secure labels
    /// can contribute an AXValue. Never retain this result across a move.
    public static func matchesPointerLabel(_ name:String, element:AXUIElement, window:AXUIElement) -> Bool {
        let info = metadata(element,[kAXWindowAttribute,kAXSubroleAttribute,kAXRoleAttribute,
                                     kAXTitleAttribute,kAXDescriptionAttribute])
        guard let parent = info[kAXWindowAttribute], CFEqual(parent,window),
              info[kAXSubroleAttribute] as? String != "AXSecureTextField" else {return false}
        if [kAXTitleAttribute,kAXDescriptionAttribute].contains(where:{
            (info[$0] as? String)?.caseInsensitiveCompare(name) == .orderedSame
        }) {return true}
        return info[kAXRoleAttribute] as? String == "AXStaticText" &&
            (attribute(element,kAXValueAttribute) as? String)?.caseInsensitiveCompare(name) == .orderedSame
    }

    private static func metadata(_ element:AXUIElement,_ keys:[String]) -> [String:AnyObject] {
        boundRead(element)
        var raw: CFArray?
        var result: [String:AnyObject] = [:]
        let status = AXUIElementCopyMultipleAttributeValues(element,keys as CFArray,[],&raw)
        // A timeout is not an unsupported key. Avoid seven serial retries.
        guard status != .cannotComplete, status != .invalidUIElement else {return [:]}
        guard status == .success,
              let raw, CFArrayGetCount(raw) == keys.count else {
            for key in keys {result[key] = attribute(element,key)}
            return result
        }
        for (key,value) in zip(keys,raw as [AnyObject]) {
            if CFGetTypeID(value) == CFNullGetTypeID() {continue}
            if CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(value as! AXValue) == .axError {
                if key == kAXSubroleAttribute {result[key] = attribute(element,key)}
                continue
            }
            result[key] = value
        }
        return result
    }

    /// Fast path for an already focused, single standard document. The host
    /// still checks overlays and cancellation immediately before posting.
    public static func matchesKeyboardTarget(app:AXUIElement,window:AXUIElement,
                                             title:String,bounds:CGRect) -> Bool {
        matchesFocusedTarget(app:app,window:window,title:title,bounds:bounds)
    }

    /// Recheck the active document with two grouped reads. Pointer callers
    /// must also check the live receiver and overlays for each event.
    public static func matchesFocusedTarget(app:AXUIElement,window:AXUIElement,
                                            title:String,bounds:CGRect) -> Bool {
        guard let root = attributes(app,[kAXWindowsAttribute,kAXFocusedWindowAttribute]),
              let windows = root[0] as? [AXUIElement], windows.count == 1,
              CFEqual(windows[0],window), CFEqual(root[1],window),
              let info = attributes(window,[kAXSubroleAttribute,kAXTitleAttribute,
                   kAXMinimizedAttribute,kAXPositionAttribute,kAXSizeAttribute]),
              info[0] as? String == kAXStandardWindowSubrole, info[1] as? String == title,
              info[2] as? Bool == false, CFGetTypeID(info[3]) == AXValueGetTypeID(),
              CFGetTypeID(info[4]) == AXValueGetTypeID() else {return false}
        var origin = CGPoint.zero, size = CGSize.zero
        return AXValueGetValue(info[3] as! AXValue,.cgPoint,&origin) &&
               AXValueGetValue(info[4] as! AXValue,.cgSize,&size) &&
               CGRect(origin:origin,size:size) == bounds
    }

    /// Return true only when both window selectors agree. The caller must
    /// separately establish application activation and window eligibility.
    public static func isFrontDocument(_ window:AXUIElement, in app:AXUIElement) -> Bool {
        let keys = [kAXFocusedWindowAttribute,kAXMainWindowAttribute]
        if let pair = attributes(app,keys) {
            return CFEqual(pair[0],window) && CFEqual(pair[1],window)
        }
        return keys.allSatisfy {key in
            guard let value = attribute(app,key) else {return false}
            return CFEqual(value,window)
        }
    }

    public static func focusedWindow(in app: AXUIElement, among windows: [AXUIElement]) -> AXUIElement? {
        if let raw = attribute(app,kAXFocusedWindowAttribute),
           CFGetTypeID(raw) == AXUIElementGetTypeID() {
            var node = raw as! AXUIElement
            for _ in 0..<16 {
                if let match = windows.first(where:{CFEqual($0,node)}) {return match}
                guard let role = attribute(node,kAXRoleAttribute) as? String,
                      role == "AXSheet" || role == "AXPopover",
                      let parent = attribute(node,kAXParentAttribute),
                      CFGetTypeID(parent) == AXUIElementGetTypeID() else {break}
                node = parent as! AXUIElement
            }
        }
        guard let main = attribute(app,kAXMainWindowAttribute) else {return nil}
        return windows.first {CFEqual($0,main)}
    }

    public static func bounds(of element: AXUIElement) -> CGRect? {
        let pair = attributes(element,[kAXPositionAttribute,kAXSizeAttribute])
        guard let pos = pair?[0] ?? attribute(element, kAXPositionAttribute),
              let size = pair?[1] ?? attribute(element, kAXSizeAttribute),
              CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, extent = CGSize.zero
        guard AXValueGetValue(pos as! AXValue, .cgPoint, &point),
              AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
        return CGRect(origin: point, size: extent)
    }
}

/// Single-window capture only. The host owns consent and checks document identity.
public struct GlideWindowCapture: Sendable {
    public enum Failure: Error { case permissionRequired, changedWindow, invalidImage }

    public let windowID: CGWindowID
    public let bounds: CGRect
    public let jpeg: Data
    public let outsideCaretDigest: Data?
    public let readbackPixels: GlideReadbackPixels?
    public let windowContent: GlideWindowContent?
    public let captured: ContinuousClock.Instant

    /// Validate the capture handle against live Accessibility facts and WindowServer.
    /// This establishes identity only. Visual decisions still need fresh pixels.
    public static func matchesLiveTarget(_ source: SCWindow, pid: pid_t, windowID: CGWindowID,
                                         bounds: CGRect, title: String, target:AXUIElement? = nil) -> Bool {
        source.owningApplication?.processID == pid && source.windowID == windowID &&
        source.frame == bounds && (source.title == title || target.map {
            GlideAccessibility.windowID(for:$0) == windowID &&
            GlideAccessibility.attribute($0,kAXTitleAttribute) as? String == title
        } == true) && isCurrent(source,target:target)
    }

    // AX rounds panel edges independently of ScreenCaptureKit. This tolerance
    // never identifies a window or authorizes input at an old coordinate.
    static func panelMatches(_ bounds: CGRect?, _ frame: CGRect) -> Bool {
        guard let bounds, !bounds.isEmpty, !frame.isEmpty else { return false }
        return abs(bounds.minX - frame.minX) <= 2 && abs(bounds.minY - frame.minY) <= 2
            && abs(bounds.maxX - frame.maxX) <= 2 && abs(bounds.maxY - frame.maxY) <= 2
    }

    public static func isCurrent(_ window: SCWindow, target:AXUIElement? = nil) -> Bool {
        let exact = target.flatMap { GlideAccessibility.windowID(for:$0) }
        if let exact, exact != window.windowID {return false}
        guard window.isOnScreen,
              let pid = window.owningApplication?.processID,
              let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0)
                as? [[String:Any]] else { return false }
        // Floating panels require an explicit, live AX window on both
        // sides of the capture. Never infer their identity by geometry.
        if window.windowLayer != 0 {
            var owner: pid_t = 0
            guard (1...20).contains(window.windowLayer), let target,
                  exact == window.windowID, AXUIElementGetPid(target, &owner) == .success,
                  owner == pid, GlideAccessibility.attribute(target, kAXRoleAttribute) as? String == kAXWindowRole,
                  panelMatches(GlideAccessibility.bounds(of: target), window.frame) else { return false }
        }
        let matches = rows.filter { row in
            guard row[kCGWindowOwnerPID as String] as? pid_t == pid,
                  row[kCGWindowLayer as String] as? Int == Int(window.windowLayer),
                  let rect = row[kCGWindowBounds as String] as? NSDictionary else { return false }
            if let exact, row[kCGWindowNumber as String] as? CGWindowID != exact {return false}
            let bounds = CGRect(dictionaryRepresentation: rect)
            return window.windowLayer == 0 ? bounds == window.frame : panelMatches(bounds, window.frame)
        }
        return matches.count == 1 && matches.first?[kCGWindowNumber as String] as? CGWindowID == window.windowID
    }

    // ScreenCaptureKit can vary edge alpha on identical premultiplied
    // RGB samples. JPEG has no alpha. Composite over black by using the
    // already premultiplied channels directly, without unpremultiplication.
    // Retain the original capture for all raw pixel and caret fingerprints.
    static func opaqueJPEGSource(_ image:CGImage) -> CGImage {
        guard image.bitsPerPixel == 32, image.bitsPerComponent == 8,
              image.alphaInfo == .premultipliedFirst,
              let space = image.colorSpace, space.model == .rgb,
              let provider = image.dataProvider else {return image}
        let flags = image.bitmapInfo.rawValue & ~CGBitmapInfo.alphaInfoMask.rawValue
        let info = CGBitmapInfo(rawValue:flags | CGImageAlphaInfo.noneSkipFirst.rawValue)
        return CGImage(width:image.width,height:image.height,bitsPerComponent:8,bitsPerPixel:32,
                       bytesPerRow:image.bytesPerRow,space:space,bitmapInfo:info,provider:provider,
                       decode:image.decode,shouldInterpolate:image.shouldInterpolate,
                       intent:image.renderingIntent) ?? image
    }

    public enum Detail: Sendable {
        case preview, readable

        func scale(for bounds:CGRect, native:CGFloat) -> CGFloat {
            let edge = max(bounds.width,bounds.height)
            // Preserve small glyphs in wide documents without enlarging
            // ordinary previews or upsampling a non-Retina source.
            let limit:CGFloat = self == .preview ? 1280 : min(1920,max(1280,edge))
            return min(native,limit / edge)
        }

        // Odd-sized captures can produce an unstable trailing row or
        // column after JPEG chroma subsampling on an unchanged window.
        func dimension(_ scaled:CGFloat) -> Int {
            let pixels = max(1,Int(scaled))
            return self == .readable && pixels > 1 ? pixels - pixels % 2 : pixels
        }
    }

    @MainActor public static func capture(_ window: SCWindow, caret:GlideCaret? = nil, target:AXUIElement? = nil,
                                          detail:Detail = .preview) async throws -> Self {
        try Task.checkCancellation()
        guard CGPreflightScreenCaptureAccess() else { throw Failure.permissionRequired }
        let bounds = window.frame
        guard bounds.width > 1, bounds.height > 1, isCurrent(window,target:target) else { throw Failure.changedWindow }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        let scale = detail.scale(for:bounds,native:CGFloat(filter.pointPixelScale))
        config.width = detail.dimension(bounds.width * scale)
        config.height = detail.dimension(bounds.height * scale)
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let captured = ContinuousClock.now
        try Task.checkCancellation()
        guard isCurrent(window,target:target) else { throw Failure.changedWindow }
        let bitmap = NSBitmapImageRep(cgImage: Self.opaqueJPEGSource(image))
        var encoded = bitmap.representation(using:.jpeg,properties:[.compressionFactor:0.8])
        if detail == .readable, let size = encoded?.count, size > 2_000_000 {
            encoded = bitmap.representation(using:.jpeg,properties:[.compressionFactor:0.55])
        }
        guard let jpeg = encoded, jpeg.count <= 2_000_000 else {throw Failure.invalidImage}
        let readback = caret.flatMap { cursor in
            target.flatMap { GlideReadbackPixels.capture(image,in:bounds,window:$0,caret:cursor) }
        }
        return Self(windowID:window.windowID,bounds:bounds,jpeg:jpeg,
                    outsideCaretDigest:caret?.fingerprint(image,in:bounds),readbackPixels:readback,
                    windowContent:detail == .readable ? target.flatMap {GlideWindowContent.capture(image,in:bounds,window:$0)} : nil,
                    captured:captured)
    }
}
