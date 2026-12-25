import SwiftUI
#if SWIFT_PACKAGE
import GlideVoice
#endif

public struct GlideVoiceControls: View {
    @ObservedObject private var voice: GlideVoiceSession
    private let stoppable: Bool
    private let help: String
    private let stopLabel: String
    private let toggle: () -> Void
    private let stop: () -> Void
    @State private var micHover = false

    public init(voice: GlideVoiceSession, stoppable: Bool, help: String = "Start Voice",
                stopLabel: String = "Stop", toggle: @escaping () -> Void, stop: @escaping () -> Void) {
        self.voice = voice
        self.stoppable = stoppable
        self.help = help
        self.stopLabel = stopLabel
        self.toggle = toggle
        self.stop = stop
    }

    public var body: some View {
        HStack(spacing:8) {
            Button(action: toggle) {
                Image(systemName:voice.enabled ? "waveform.circle.fill":"mic").foregroundStyle(voice.enabled ? Color.mint:Color.white).font(.system(size:14))
                    .frame(width:24,height:24,alignment:.center)
                    .background(Circle().fill(.white.opacity(micHover ? 0.12:0)).frame(width:24,height:24))
                    .contentShape(Circle())
            }.onHover {micHover = $0}.accessibilityLabel(voice.enabled ? "Stop Voice":"Start Voice")
             .help(voice.enabled ? "Stop Voice" : help)
            if stoppable {
                Button(action: stop) {
                    Image(systemName:"stop.fill").font(.system(size:10)).foregroundStyle(.black.opacity(0.72))
                        .frame(width:24,height:24).background(.white,in:Circle())
                }.keyboardShortcut(.cancelAction).accessibilityLabel(stopLabel)
            }
        }
        .frame(height:24)
        .transaction { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
    }
}

public struct GlideVoiceCaption: View {
    @ObservedObject private var voice: GlideVoiceSession
    private let placeholder: String
    public init(voice: GlideVoiceSession, placeholder: String = "Speak to your agent…") {
        self.voice = voice
        self.placeholder = placeholder
    }
    public var body: some View {
        Group {
            if !voice.speaking { VoiceWaveform(meter: voice.meter) }
            Text(voice.caption.isEmpty ? placeholder : voice.caption).lineLimit(3)
        }
    }
}

public struct GlideActionReview: View {
    private let preview: NSImage?
    private let proposal: String
    public init(preview: NSImage? = nil, proposal: String) {
        self.preview = preview
        self.proposal = proposal
    }
    public var body: some View {
        Group {
            if let preview {
                Image(nsImage:preview).resizable().scaledToFit()
                    .frame(maxWidth:400,maxHeight:210).accessibilityLabel("Selected window preview")
            }
            if !proposal.isEmpty {
                ScrollView {
                    Text(proposal).frame(maxWidth:.infinity,alignment:.leading).textSelection(.enabled)
                }.frame(height:min(180,CGFloat(proposal.count / 46 + proposal.components(separatedBy:"\n").count + 1)*19))
            }
        }
    }
}
