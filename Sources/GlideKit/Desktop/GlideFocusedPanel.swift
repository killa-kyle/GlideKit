import AppKit

extension GlideAccessibility {
    /// Resolve only through the current focus chain. An attached but
    /// inactive sibling (including a stale naming popover) never qualifies.
    public static func focusedPanel(in root: AXUIElement, document: AXUIElement)
      -> (sheet: AXUIElement, field: AXUIElement)? {
        guard let focus = attribute(root,kAXFocusedUIElementAttribute),
              CFGetTypeID(focus) == AXUIElementGetTypeID(),
              let front = attribute(root,kAXFocusedWindowAttribute) else {return nil}
        let field = focus as! AXUIElement
        guard let role = attribute(field,kAXRoleAttribute) as? String,
              role != "AXSecureTextField",
              attribute(field,kAXSubroleAttribute) as? String != "AXSecureTextField" else {return nil}
        var current = field
        var panel: AXUIElement?
        var frontSeen = false
        for _ in 0..<16 {
            if CFEqual(current,front) {frontSeen = true}
            if CFEqual(current,document) {
                guard let panel else {return nil}
                // AXFocusedWindow can name an older sibling sheet. Require
                // independent field and document focus on this exact chain.
                if !frontSeen {
                    guard CFGetTypeID(front) == AXUIElementGetTypeID(),
                          attribute(front as! AXUIElement,kAXRoleAttribute) as? String == "AXSheet",
                          attribute(document,kAXMainAttribute) as? Bool == true,
                          attribute(field,kAXFocusedAttribute) as? Bool == true else {return nil}
                }
                return (panel,field)
            }
            guard let kind = attribute(current,kAXRoleAttribute) as? String,
                  kind != "AXMenu", kind != "AXMenuItem" else {return nil}
            if kind == "AXSheet" || kind == "AXPopover" {
                if panel == nil {panel = current}
            } else if kind == "AXWindow" {return nil}
            guard let next = attribute(current,kAXParentAttribute),
                  CFGetTypeID(next) == AXUIElementGetTypeID() else {return nil}
            current = next as! AXUIElement
        }
        return nil
    }
}
