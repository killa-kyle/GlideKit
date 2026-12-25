import SwiftUI

/// The host supplies its own leading artwork, actions, focus binding and submission policy.
public struct GlideComposer<Mark: View, Actions: View>: View {
    @Binding private var draft: String
    private let focus: FocusState<Bool>.Binding
    private let highlighted: Bool
    private let prompt: String
    private let label: String
    private let submit: () -> Void
    private let mark: Mark
    private let actions: Actions

    public init(draft: Binding<String>, focus: FocusState<Bool>.Binding, highlighted: Bool,
                prompt: String, label: String, submit: @escaping () -> Void,
                @ViewBuilder mark: () -> Mark, @ViewBuilder actions: () -> Actions) {
        self._draft = draft
        self.focus = focus
        self.highlighted = highlighted
        self.prompt = prompt
        self.label = label
        self.submit = submit
        self.mark = mark()
        self.actions = actions()
    }

    public var body: some View {
        let multiline = draft.count > 50 || draft.contains("\n")
        return VStack(alignment:.trailing,spacing:6) {
            HStack(spacing:6) {
                TextField("",text:$draft,prompt:Text(prompt).foregroundColor(.white.opacity(0.72)),axis:.vertical)
                    .textFieldStyle(.plain).focused(focus).lineLimit(1...7)
                    .fixedSize(horizontal:false,vertical:true)
                    .accessibilityLabel(label)
                    .onSubmit(submit)
                if !multiline {actions}
            }.frame(minHeight:18)
            if multiline {actions}
        }
        .padding(.leading,37)
        .overlay(alignment:multiline ? .topLeading : .leading) { mark.padding(.leading,10) }
        .padding(.trailing,8)
        .padding(.vertical,multiline ? 10:7)
        .frame(width:GlideComposerLayout.width(for:draft))
        .background(Color(white:0.132).opacity(0.97),in:RoundedRectangle(cornerRadius:19,style:.continuous))
        .overlay(RoundedRectangle(cornerRadius:19,style:.continuous).strokeBorder(
            highlighted ? Color.accentColor : Color.white.opacity(0.17),
            lineWidth:highlighted ? 2 : 1).allowsHitTesting(false))
    }
}

public enum GlideComposerLayout {
    public static func width(for draft:String) -> CGFloat {
        guard draft.utf8.count < 256, !draft.contains(where: \.isNewline) else {return 430}
        let font = NSFont.systemFont(ofSize:13,weight:.medium)
        return (draft as NSString).size(withAttributes:[.font:font]).width > 134 ? 430 : 242
    }
}
