#if SWIFT_PACKAGE
import GlideVoice
#endif
import SwiftUI

public struct VoiceWaveform:View {
    public init(meter:GlideVoiceMeter) { self.meter = meter }
    @ObservedObject var meter:GlideVoiceMeter
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    public var body:some View {
        HStack(spacing:1.5) {
            ForEach(0..<5,id:\.self) { i in
                Capsule().frame(width:1.5,height:height(i))
            }
        }
        .frame(width:16,height:16)
        .foregroundStyle(.mint)
        .opacity(reduceMotion && meter.value == 0 ? 0.55 : 1)
        .animation(reduceMotion ? nil : .linear(duration:0.045),value:meter.value)
        .accessibilityHidden(true)
    }
    private func height(_ index:Int) -> CGFloat {
        let weight = Double(3 - abs(2 - index))
        return 2 + weight * (reduceMotion ? 3 : 1.2 + 3.4 * meter.value)
    }
}
