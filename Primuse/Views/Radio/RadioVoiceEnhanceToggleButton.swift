import SwiftUI

/// 直播电台播放页快捷人声增强键（iOS 与 macOS 共用，按电台保存开关并复用音频引擎人声增强 DSP）。
struct RadioVoiceEnhanceToggleButton: View {
    enum Style {
        case capsule(primary: Color, accent: Color)
        case circle(primary: Color, onAccent: Color, accent: Color)
    }

    let style: Style
    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        if player.canToggleCurrentRadioVoiceEnhancement {
            let active = player.currentRadioVoiceEnhancementActive
            Button {
                player.toggleCurrentRadioVoiceEnhancement()
            } label: {
                switch style {
                case let .capsule(primary, accent):
                    HStack(spacing: 5) {
                        Image(systemName: "waveform")
                            .font(.caption.weight(.semibold))
                        Text("spoken_word_voice_boost")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(active ? Color.white : primary)
                    .padding(.horizontal, 11)
                    .frame(height: 30)
                    .background(active ? AnyShapeStyle(accent) : AnyShapeStyle(.ultraThinMaterial), in: Capsule())
                case let .circle(primary, onAccent, accent):
                    Image(systemName: "waveform")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(active ? onAccent : primary)
                        .frame(width: 34, height: 34)
                        .background(active ? accent.opacity(0.9) : Color.clear, in: Circle())
                        .contentShape(Circle())
                }
            }
            .buttonStyle(.plain)
            #if os(iOS)
            .sensoryFeedback(.selection, trigger: active)
            #else
            .pmGlassControl(Circle())
            .help(Text("spoken_word_voice_boost"))
            #endif
            .accessibilityLabel(Text("spoken_word_voice_boost"))
            .accessibilityValue(Text(active ? "a11y_value_on" : "a11y_value_off"))
            .accessibilityAddTraits(active ? .isSelected : [])
        }
    }
}
