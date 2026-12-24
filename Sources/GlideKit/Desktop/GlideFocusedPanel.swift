import AppKit

extension GlideAccessibility {
    /// Some apps expose an inline editor directly in AXWindows and remove
    /// AXFocusedWindow until editing ends. Require positive ownership evidence.
    public static func inlineEditor(in app:AXUIElement, document:AXUIElement) -> AXUIElement? {
        guard let main = attribute(app,kAXMainWindowAttribute),CFEqual(main,document),
              let raw = attribute(app,kAXFocusedUIElementAttribute),
              CFGetTypeID(raw) == AXUIElementGetTypeID() else {return nil}
        let field = raw as! AXUIElement
        guard attribute(field,kAXRoleAttribute) as? String == "AXTextField",
              attribute(field,kAXSubroleAttribute) as? String != "AXSecureTextField",
              attribute(field,kAXFocusedAttribute) as? Bool == true,
              let parent = attribute(field,kAXParentAttribute),CFEqual(parent,app),
              let windows = attribute(app,kAXWindowsAttribute) as? [AXUIElement],
              windows.contains(where:{CFEqual($0,field)}),
              let rect = bounds(of:field), !rect.isEmpty,
              let frame = bounds(of:document),frame.contains(rect) else {return nil}
        var focused:CFTypeRef?
        let result = AXUIElementCopyAttributeValue(app,kAXFocusedWindowAttribute as CFString,&focused)
        guard result == .noValue || result == .attributeUnsupported ||
              (result == .success && focused.map {CFEqual($0,document)} == true) else {return nil}
        return field
    }

    /// Resolve only through the current focus chain. An attached but
    /// inactive sibling (including a stale naming popover) never qualifies.
    public static func focusedPanel(in root: AXUIElement, document: AXUIElement)
      -> (sheet: AXUIElement, field: AXUIElement)? {
        panelPath(in:root,document:document).map { ($0.sheet,$0.field) }
    }

    /// Innermost first. A containing sheet is part of the same interaction,
    /// but a sibling panel is never in this path.
    public static func panelPath(in root:AXUIElement, document:AXUIElement)
      -> (sheet:AXUIElement, field:AXUIElement, ancestors:[AXUIElement])? {
        resolvePanel(in:root,document:document,read:attribute)
    }

    static func resolvePanel(in root:AXUIElement, document:AXUIElement,
                             read:(AXUIElement,String) -> CFTypeRef?)
      -> (sheet:AXUIElement, field:AXUIElement, ancestors:[AXUIElement])? {
        guard let focus = read(root,kAXFocusedUIElementAttribute),
              CFGetTypeID(focus) == AXUIElementGetTypeID(),
              let front = read(root,kAXFocusedWindowAttribute) else {return nil}
        let field = focus as! AXUIElement
        guard let role = read(field,kAXRoleAttribute) as? String,
              role != "AXSecureTextField",
              read(field,kAXSubroleAttribute) as? String != "AXSecureTextField" else {return nil}
        var current = field
        var panels = [AXUIElement]()
        var frontSeen = false
        for _ in 0..<16 {
            if CFEqual(current,front) {frontSeen = true}
            if CFEqual(current,document) {
                guard let panel = panels.first else {return nil}
                // AXFocusedWindow can name an older sibling sheet. Require
                // independent field and document focus on this exact chain.
                if !frontSeen {
                    guard CFGetTypeID(front) == AXUIElementGetTypeID(),
                          read(front as! AXUIElement,kAXRoleAttribute) as? String == "AXSheet",
                          read(document,kAXMainAttribute) as? Bool == true,
                          read(field,kAXFocusedAttribute) as? Bool == true else {return nil}
                }
                return (panel,field,Array(panels.dropFirst()))
            }
            guard let kind = read(current,kAXRoleAttribute) as? String,
                  kind != "AXMenu", kind != "AXMenuItem" else {return nil}
            if kind == "AXSheet" || kind == "AXPopover" {
                panels.append(current)
            } else if kind == "AXWindow" {return nil}
            guard let next = read(current,kAXParentAttribute),
                  CFGetTypeID(next) == AXUIElementGetTypeID() else {return nil}
            current = next as! AXUIElement
        }
        return nil
    }
}
