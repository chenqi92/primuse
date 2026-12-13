import PrimuseKit
import SwiftUI

extension NowPlayingControlFace {
    /// 播放页上「伴唱」键的样子:开着时点亮。
    static func singAlong(isEnabled: Bool) -> NowPlayingControlFace {
        NowPlayingControlFace(
            symbol: KaraokeSingAlongText.symbol,
            label: String(localized: "sing_along_title"),
            isActive: isEnabled,
            isToggle: true
        )
    }
}

/// 轻点开关伴唱，长按只打开调节面板，不会把正在使用的伴唱关掉。
struct NowPlayingSingAlongControl<Face: View>: View {
    @Environment(AudioPlayerService.self) private var player
    let style: NowPlayingControlStyle
    let dock: SingAlongDockPresentation
    @ViewBuilder let face: (NowPlayingControlFace) -> Face

    private var singAlong: KaraokeSingAlong { .shared }

    var body: some View {
        let isEnabled = singAlong.isEnabled
        let availability = KaraokeSingAlong.availability(of: player)
        #if os(iOS)
        face(.singAlong(isEnabled: isEnabled))
            .opacity(availability.keepsOriginalVocal ? 0.4 : 1)
            .frame(width: style.fixedFrame, height: style.fixedFrame)
            .contentShape(Rectangle())
            .gesture(
                LongPressGesture(minimumDuration: 0.4)
                    .onEnded { _ in showMixer() }
                    .exclusively(before: TapGesture().onEnded { tap() })
            )
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(Text("sing_along_title"))
            .accessibilityValue(Self.accessibilityValue(isEnabled: isEnabled, availability: availability))
            .accessibilityHint(Text("sing_along_long_press_hint"))
            .accessibilityAction { tap() }
            .accessibilityAction(named: Text("sing_along_level_title")) { showMixer() }
        #else
        Menu {
            Toggle("sing_along_title", isOn: Binding(snapshot: isEnabled, set: singAlong.setEnabled))
            ForEach(KaraokeSingAlongText.notes(singAlong), id: \.self) { note in Text(verbatim: note) }
        } label: {
            face(.singAlong(isEnabled: isEnabled))
        }
        .frame(width: style.fixedFrame, height: style.fixedFrame)
        #endif
    }

    #if os(iOS)
    private func showMixer() {
        PMHaptics.playbackModeToggled()
        dock.openMixer(for: player)
    }

    private func tap() {
        guard singAlong.isEnabled else { showMixer(); return }
        PMHaptics.playbackModeToggled()
        dock.dismiss()
        singAlong.setEnabled(false)
    }
    #endif

    /// 读屏读开关;正在放的东西用不了伴唱时接着读为什么。
    private static func accessibilityValue(isEnabled: Bool, availability: KaraokeSingAlongAvailability) -> Text {
        let state = isEnabled ? String(localized: "a11y_value_on") : String(localized: "a11y_value_off")
        guard availability.keepsOriginalVocal, let reason = KaraokeSingAlongText.message(availability) else {
            return Text(verbatim: state)
        }
        return Text(verbatim: "\(state), \(reason)")
    }
}
