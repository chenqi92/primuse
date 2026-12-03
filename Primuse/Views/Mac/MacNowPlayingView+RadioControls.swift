#if os(macOS)
import PrimuseKit
import SwiftUI

/// `.sheet(item:)` 要一个 Identifiable; 电台详情只认 id。
private struct MacRadioDetailTarget: Identifiable {
    let id: String
}

/// Mac 电台播放页右上角浮动按钮组。人声增强跟随统一的 `NowPlayingRadioControlLayout` 配置，默认隐藏。
struct MacRadioFloatingControls: View {
    @Binding var radioDetailStationID: String?
    @Binding var showsRadioSleepTimer: Bool
    let isWindowFullScreen: Bool
    let primaryColor: Color
    let onClose: () -> Void

    @Environment(AudioPlayerService.self) private var player
    @Environment(ThemeService.self) private var theme
    @AppStorage(NowPlayingRadioControlLayout.storageKey) private var radioControlStorage = ""

    private var showsVoiceBoostControl: Bool {
        NowPlayingRadioControlLayout.decode(radioControlStorage).isShown(.voiceBoost)
    }

    var body: some View {
        HStack(spacing: 8) {
            if let station = player.currentRadioStation {
                Button { radioDetailStationID = station.id } label: {
                    circleIcon("clock.arrow.circlepath")
                }
                .buttonStyle(.plain)
                .pmGlassControl(Circle())
                .help(Text("radio_detail_heard_title"))
                .accessibilityLabel(Text("radio_detail_heard_title"))
                .sheet(item: Binding(
                    get: { radioDetailStationID.map(MacRadioDetailTarget.init) },
                    set: { radioDetailStationID = $0?.id }
                )) { target in
                    RadioStationDetailView(stationID: target.id)
                        .frame(minWidth: 420, minHeight: 540)
                }
            }
            if showsVoiceBoostControl {
                RadioVoiceEnhanceToggleButton(
                    style: .circle(primary: primaryColor, onAccent: theme.onAccent, accent: theme.accentColor)
                )
            }
            Button { showsRadioSleepTimer.toggle() } label: {
                circleIcon(
                    player.isSleepTimerActive ? "moon.zzz.fill" : "moon.zzz",
                    tint: player.isSleepTimerActive ? theme.onAccent : nil,
                    fill: player.isSleepTimerActive ? theme.accentColor.opacity(0.9) : nil
                )
                .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .pmGlassControl(Circle())
            .help(player.isSleepTimerActive ? Text("sleep_timer_active") : Text("sleep_timer"))
            .accessibilityLabel(player.isSleepTimerActive ? Text("sleep_timer_active") : Text("sleep_timer"))
            .popover(isPresented: $showsRadioSleepTimer, arrowEdge: .bottom) {
                MacSleepTimerPopover {
                    showsRadioSleepTimer = false
                }
                .focusEffectDisabled()
            }
            if let url = player.currentRadioStation?.url {
                ShareLink(item: url) {
                    circleIcon("square.and.arrow.up")
                }
                .buttonStyle(.plain)
                .pmGlassControl(Circle())
                .help(Text("share"))
                .accessibilityLabel(Text("share"))
            }
            if !isWindowFullScreen {
                Button(action: onClose) { circleIcon("chevron.down") }
                    .buttonStyle(.plain)
                    .pmGlassControl(Circle())
                    .help(Text("close"))
                    .accessibilityLabel(Text("close"))
                    .keyboardShortcut(.cancelAction)
            }
        }
    }

    private func circleIcon(_ symbol: String, tint: Color? = nil, fill: Color? = nil) -> some View {
        ZStack {
            if let fill {
                Circle().fill(fill)
            }
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint ?? primaryColor.opacity(0.85))
        }
        .frame(width: 36, height: 36)
        .contentShape(Circle())
    }
}
#endif
