import AppKit
import CryptoKit

/// Local evidence for a focused editor. Keep this on the client. The value
/// and document URL are hashed at capture and never retained as strings.
public struct GlideEditorSnapshot:Equatable {
    public struct SelectionChanged:LocalizedError {
        public init() {}
        public var errorDescription:String? {"The text or selection changed. I stopped before replacing it."}
    }

    public let field:AXUIElement
    public let digest:SHA256.Digest
    public let source:SHA256.Digest?
    public let selection:NSRange
    private let window:AXUIElement
    private let length:Int

    public static func ==(lhs:Self,rhs:Self) -> Bool {
        lhs.sameContent(as:rhs) && lhs.selection == rhs.selection
    }

    public func sameContent(as other:Self) -> Bool {
        CFEqual(window,other.window) && CFEqual(field,other.field) &&
            source == other.source && digest == other.digest
    }

    /// No editor text or document length leaves the host.
    public var caretPosition:String? {
        guard selection.length == 0 else {return nil}
        if length == 0 {return "empty document"}
        if selection.location == 0 {return "document start"}
        if selection.location == length {return "document end"}
        return "inside the document"
    }

    public var fullySelected:Bool {selection.location == 0 && selection.length == length}

    /// Re-read immediately before posting the replacement, after any waits.
    /// The application still owns focus, overlay and interruption checks.
    @MainActor public func checkReplacement(in app:AXUIElement) throws {
        guard let now = Self.focused(in:app,window:window,includeTextFields:true),
              sameContent(as:now), now.fullySelected else {throw SelectionChanged()}
    }

    @MainActor public static func focused(in app:AXUIElement,window:AXUIElement,
                                          includeTextFields:Bool = false) -> Self? {
        capture(in:app,window:window,includeTextFields:includeTextFields)?.current
    }

    public struct DeliveryChanged:LocalizedError {
        public init() {}
        public var errorDescription:String? {"The editor changed or didn’t confirm the last input. I stopped typing. Check the partial edit."}
    }

    /// Predict one literal insertion locally. Retain only digests and offsets
    /// between events, including when replacing a nonempty selection.
    @MainActor public func expecting(_ literal:String,in app:AXUIElement) throws -> Self {
        guard let observed = Self.capture(in:app,window:window,includeTextFields:true),
              observed.current == self, let range = Range(selection,in:observed.text) else {throw DeliveryChanged()}
        let next = observed.text.replacingCharacters(in:range,with:literal)
        guard next.utf8.count <= 1_048_576 else {throw DeliveryChanged()}
        return Self(field:field,digest:SHA256.hash(data:Data(next.utf8)),source:source,
                    selection:NSRange(location:selection.location + literal.utf16.count,length:0),
                    window:window,length:next.utf16.count)
    }

    /// Wait only while AX still reports the previous state. Any other visible
    /// change invalidates the remainder immediately. Never replay a posted key.
    @MainActor public func confirm(after previous:Self,in app:AXUIElement,
                                   timeout:Duration = .milliseconds(120)) async throws {
        let deadline = ContinuousClock.now.advanced(by:timeout)
        while true {
            try Task.checkCancellation()
            guard let now = Self.focused(in:app,window:window,includeTextFields:true) else {throw DeliveryChanged()}
            if now == self {return}
            guard now == previous, ContinuousClock.now < deadline else {throw DeliveryChanged()}
            try await Task.sleep(for:.milliseconds(3))
        }
    }

    @MainActor private static func capture(in app:AXUIElement,window:AXUIElement,
                                           includeTextFields:Bool) -> (current:Self,text:String)? {
        guard let focus = GlideAccessibility.attribute(app,kAXFocusedUIElementAttribute),
              CFGetTypeID(focus) == AXUIElementGetTypeID() else {return nil}
        let field = focus as! AXUIElement
        guard let role = GlideAccessibility.attribute(field,kAXRoleAttribute) as? String,
              role == "AXTextArea" || (includeTextFields && ["AXTextField","AXComboBox","AXSearchField"].contains(role)),
              GlideAccessibility.attribute(field,kAXSubroleAttribute) as? String != "AXSecureTextField",
              GlideAccessibility.attribute(field,kAXWindowAttribute).map({CFEqual($0,window)}) ??
                (includeTextFields && GlideAccessibility.focusedPanel(in:app,document:window).map({CFEqual($0.field,field)}) == true),
              let info = GlideAccessibility.attributes(field,[kAXValueAttribute,kAXSelectedTextRangeAttribute]),
              let text = info[0] as? String, text.utf8.count <= 1_048_576,
              CFGetTypeID(info[1]) == AXValueGetTypeID() else {return nil}
        var range = CFRange()
        let length = text.utf16.count
        guard AXValueGetValue(info[1] as! AXValue,.cfRange,&range),
              range.location >= 0, range.length >= 0, range.location <= length,
              range.length <= length - range.location else {return nil}
        let source = GlideAccessibility.attribute(window,kAXDocumentAttribute) as? String
        return (Self(field:field,digest:SHA256.hash(data:Data(text.utf8)),
                    source:source.map {SHA256.hash(data:Data($0.utf8))},
                    selection:NSRange(location:range.location,length:range.length),window:window,length:length),text)
    }
}
