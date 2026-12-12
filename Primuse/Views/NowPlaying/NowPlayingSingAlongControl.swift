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

/// 播放页上的「伴唱」键(#595,`NowPlayingControlAction.singAlong`):点一下开关伴唱,长按是和「更多」里
/// 一样的伴唱子菜单(原唱留多少、此刻为什么还是原唱)。和「播放方式」键一样是带 primaryAction 的 `Menu`。
///
/// 点一下不直接开关的两种情况见 `KaraokeSingAlongPolicy.controlTap`:打开要先下载 AI 模型时先说明、点了下载才开;
/// 正在放的东西用不了伴唱时键画淡一些,点了说明为什么,高保真直通给一键切到音效输出。
/// 伴唱和播放器的状态只在这颗键自己的视图里读;问模型在不在要碰托管资源包,只在点下去时问。
struct NowPlayingSingAlongControl<Face: View>: View {
    @Environment(AudioPlayerService.self) private var player
    let style: NowPlayingControlStyle
    /// 照这颗键所在位置的画法画出来的图标(播放页的 `controlLabel`)。
    @ViewBuilder let face: (NowPlayingControlFace) -> Face
    @State private var prompt: KaraokeSingAlongPolicy.ControlTap? = nil

    private var singAlong: KaraokeSingAlong { .shared }

    var body: some View {
        let isEnabled = singAlong.isEnabled
        let availability = KaraokeSingAlong.availability(of: player)
        Menu {
            KaraokeSingAlongMenuItems()
        } label: {
            face(.singAlong(isEnabled: isEnabled))
                .opacity(availability.keepsOriginalVocal ? 0.4 : 1)
        } primaryAction: {
            tap()
        }
        .frame(width: style.fixedFrame, height: style.fixedFrame)
        .accessibilityLabel(Text("sing_along_title"))
        .accessibilityValue(Self.accessibilityValue(isEnabled: isEnabled, availability: availability))
        .accessibilityHint(Text("sing_along_long_press_hint"))
        .alert(
            String(localized: "sing_along_title"),
            isPresented: Binding(get: { prompt != nil }, set: { if !$0 { prompt = nil } }),
            presenting: prompt
        ) { shown in
            switch shown {
            case .confirmModelDownload:
                Button(String(format: String(localized: "karaoke_ai_download_format"), Self.modelSize)) {
                    singAlong.setEnabled(true)
                }
                Button(String(localized: "cancel"), role: .cancel) {}
            case .explain(.highFidelityOutput):
                Button(String(localized: "karaoke_use_effects_output")) { useEffectsOutput() }
                Button(String(localized: "cancel"), role: .cancel) {}
            case .explain, .toggle:
                Button(String(localized: "done"), role: .cancel) {}
            }
        } message: { shown in
            Text(verbatim: Self.message(for: shown))
        }
        #if os(iOS)
        // 长按的菜单里开关、换原唱音量时不收起,能连着改。
        .menuActionDismissBehavior(.disabled)
        #endif
    }

    private func tap() {
        let action = KaraokeSingAlongPolicy.controlTap(
            isEnabled: singAlong.isEnabled,
            model: singAlong.modelStatus,
            availability: KaraokeSingAlong.availability(of: player)
        )
        guard action == .toggle else {
            prompt = action
            return
        }
        PMHaptics.playbackModeToggled()
        singAlong.setEnabled(!singAlong.isEnabled)
    }

    /// 高保真直通时的一键解决:切到音效输出。伴唱原来关着就顺手打开(点这颗键本来就是要开);
    /// 要先下载模型的不在这里开,下一次点时先说明再下载。
    private func useEffectsOutput() {
        player.playbackSettings.outputMode = .effects
        guard !singAlong.isEnabled else { return }
        let next = KaraokeSingAlongPolicy.controlTap(isEnabled: false, model: singAlong.modelStatus, availability: .available)
        if next == .toggle { singAlong.setEnabled(true) }
    }

    private static var modelSize: String {
        ByteCountFormatter.string(fromByteCount: KaraokeVocalModel.approximateDownloadBytes, countStyle: .file)
    }

    private static func message(for prompt: KaraokeSingAlongPolicy.ControlTap) -> String {
        switch prompt {
        case .confirmModelDownload:
            String(localized: "sing_along_hint") + "\n\n"
                + String(format: String(localized: "karaoke_ai_download_on_enable_format"), modelSize)
        case .explain(let reason):
            KaraokeSingAlongText.message(reason) ?? ""
        case .toggle:
            ""
        }
    }

    /// 读屏读开关;正在放的东西用不了伴唱时接着读为什么。
    private static func accessibilityValue(isEnabled: Bool, availability: KaraokeSingAlongAvailability) -> Text {
        let state = isEnabled ? String(localized: "a11y_value_on") : String(localized: "a11y_value_off")
        guard availability.keepsOriginalVocal, let reason = KaraokeSingAlongText.message(availability) else {
            return Text(verbatim: state)
        }
        return Text(verbatim: "\(state), \(reason)")
    }
}
