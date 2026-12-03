import SwiftUI

/// 直播电台播放页人声增强键（iOS 底部工具行与 macOS 浮动栏共用，按电台保存开关并复用统一人声增强链路）。
struct RadioVoiceEnhanceToggleButton: View {
    enum Style {
        case bottomRow(secondary: Color, accent: Color)
        case circle(primary: Color, onAccent: Color, accent: Color)
    }

    let style: Style
    @Environment(AudioPlayerService.self) private var player

    var body: some View {
        if player.canToggleCurrentRadioVoiceEnhancement {
            let active = player.currentEffectiveVoiceBoostEnabled
            Button {
                player.toggleVoiceBoostForCurrentItem()
            } label: {
                switch style {
                case let .bottomRow(secondary, accent):
                    Image(systemName: active ? "waveform.circle.fill" : "waveform")
                        .frame(width: 36, height: 36)
                        .foregroundStyle(active ? accent : secondary)
                        .contentTransition(.symbolEffect(.replace))
                case let .circle(primary, onAccent, accent):
                    ZStack {
                        if active {
                            Circle().fill(accent.opacity(0.9))
                        }
                        Image(systemName: active ? "waveform.circle.fill" : "waveform")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(active ? onAccent : primary.opacity(0.85))
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .frame(width: 36, height: 36)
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

#if os(iOS)
struct LiveRadioElapsedTime: View {
    @Environment(AudioPlayerService.self) private var player
    @Environment(\.playerSurfaceIsAwake) private var surfaceIsAwake
    @State private var clock = PlayerClockSnapshot()

    var body: some View {
        let elapsed = clock.time(of: player, isAwake: surfaceIsAwake)
        if elapsed > 0 {
            Text("·")
            Text(elapsed.formattedDuration)
                .monospacedDigit()
        }
    }
}
#endif
