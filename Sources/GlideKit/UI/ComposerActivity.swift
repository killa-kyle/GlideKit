import SwiftUI

public struct ComposerActivity:View {
    public init(goal:String, started:Date, action:String, progress:String, status:String) {
        self.goal = goal
        self.started = started
        self.action = action
        self.progress = progress
        self.status = status
    }
    let goal:String
    let started:Date
    let action:String
    let progress:String
    let status:String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var detail:String {
        var lines = [String]()
        for value in [goal, action, progress, status] {
            let text = value.trimmingCharacters(in:.whitespacesAndNewlines)
            if !text.isEmpty && !lines.contains(text) { lines.append(text) }
        }
        return lines.joined(separator:"\n")
    }

    public var body:some View {
        HStack(spacing:7) {
            Group {
                if reduceMotion {
                    Circle().fill(.mint).frame(width:7,height:7)
                } else {
                    ProgressView().controlSize(.mini).tint(.mint)
                }
            }.frame(width:12,height:12).accessibilityHidden(true)
            Text(action).font(.system(size:12,weight:.medium))
                .lineLimit(1).truncationMode(.tail)
                .frame(maxWidth:.infinity,alignment:.leading)
            Text(started,style:.timer).font(.system(size:11,weight:.medium))
                .monospacedDigit().foregroundStyle(.white.opacity(0.72)).fixedSize()
        }
        .foregroundStyle(.white)
        .padding(.horizontal,11)
        .frame(width:226,height:30)
        .background(Color(white:0.132).opacity(0.97),in:Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.16)))
        .contentShape(Capsule())
        .help(detail)
        .accessibilityElement(children:.ignore)
        .accessibilityLabel(Text(detail))
        .accessibilityValue(Text(started,style:.timer))
    }
}
