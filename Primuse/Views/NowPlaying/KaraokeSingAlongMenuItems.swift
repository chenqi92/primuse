import PrimuseKit
import SwiftUI

/// 每个播放页自己管理面板，避免从一个窗口打开另一个窗口的混音器。
@Observable @MainActor
final class SingAlongDockPresentation {
    private(set) var expanded = false
    private(set) var opening = 0
}

extension SingAlongDockPresentation {
    func present() {
        opening += 1
        expanded = true
    }

    func dismiss() {
        expanded = false
    }

    func openMixer(for player: AudioPlayerService) {
        let session = KaraokeSingAlong.shared
        present()
        if Self.action(enabled: session.isEnabled, model: session.modelStatus,
                       availability: KaraokeSingAlong.availability(of: player), phase: session.phase) == .enable {
            session.setEnabled(true)
        }
    }

    enum Action: Equatable {
        case none
        case enable
        case download
        case retry
        case effectsOutput
        case unavailable(KaraokeSingAlongAvailability)
        case unsupportedSong
    }

    static func action(
        enabled: Bool, model: KaraokeSingAlongModelStatus,
        availability: KaraokeSingAlongAvailability, phase: KaraokeSingAlongPhase
    ) -> Action {
        switch KaraokeSingAlongPolicy.controlTap(isEnabled: enabled, model: model, availability: availability) {
        case .confirmModelDownload: return .download
        case .explain(.highFidelityOutput): return .effectsOutput
        case .explain(let reason): return .unavailable(reason)
        case .toggle:
            if !enabled { return .enable }
            if model == .failed || KaraokeSingAlongText.canRetry(phase) { return .retry }
            if phase == .songUnsupported { return .unsupportedSong }
            return .none
        }
    }
}

struct SingAlongMenuButton: View {
    @Environment(AudioPlayerService.self) private var player
    let dock: SingAlongDockPresentation

    var body: some View {
        if !player.isLiveRadio, !player.currentItemIsAmbient {
            let session = KaraokeSingAlong.shared
            #if os(iOS)
            Button {
                dock.openMixer(for: player)
            } label: {
                Label {
                    Text("sing_along_title")
                    if session.isEnabled {
                        Text(verbatim: KaraokeSingAlongText.summary(session.menuPhase, mix: session.mix, showsProgress: false))
                    }
                } icon: {
                    Image(systemName: KaraokeSingAlongText.symbol)
                }
            }
            .menuActionDismissBehavior(.enabled)
            .accessibilityIdentifier("nowPlaying.more.singAlong")
            #else
            Menu {
                Toggle(isOn: Binding(snapshot: session.isEnabled, set: session.setEnabled)) {
                    Text("sing_along_title")
                }
                ForEach(KaraokeSingAlongText.notes(session), id: \.self) { note in Text(verbatim: note) }
                if KaraokeSingAlongText.offersEffectsOutput(session.phase) {
                    Button("karaoke_use_effects_output") { player.playbackSettings.outputMode = .effects }
                }
                if KaraokeSingAlongText.canRetry(session.phase) {
                    Button("karaoke_ai_retry", action: session.retry)
                }
                if KaraokeSeparationService.shared.modelState == .ready {
                    Divider()
                    if KaraokeSeparationService.shared.hasModelUpdate {
                        Button("karaoke_ai_update_model") {
                            KaraokeSeparationService.shared.updateModel()
                        }
                    } else {
                        Button("karaoke_ai_check_update") {
                            KaraokeSeparationService.shared.checkAndApplyModelUpdate()
                        }
                        .disabled(KaraokeSeparationService.shared.isCheckingModelUpdate)
                    }
                }
            } label: {
                Label("sing_along_title", systemImage: KaraokeSingAlongText.symbol)
            }
            #endif
        }
    }
}

/// 伴唱在 iPhone 播放页「更多」、Mac「更多」里共用的图标、文字与说明。iPhone 的系统菜单读
/// `menuPhase`(不带进度,进度涨时菜单不重建),Mac 的第二层是自己画的,读带进度的 `phase`。
enum KaraokeSingAlongText {
    static let symbol = "waveform.badge.minus"

    /// 伴唱生效时显示两路音量，准备中或不可用时显示当前状态。
    static func summary(
        _ phase: KaraokeSingAlongPhase,
        mix: KaraokeSingAlongMix,
        showsProgress: Bool
    ) -> String {
        switch phase {
        case .off:
            return String(localized: "karaoke_ai_off")
        case .yieldingToKaraoke:
            return String(localized: "karaoke_title")
        case .idle, .aligning, .active:
            return mixTitle(mix)
        case .unavailable(let reason):
            return shortReason(reason) ?? mixTitle(mix)
        case .downloadingModel(let fraction):
            let title = String(localized: "karaoke_ai_downloading")
            return showsProgress ? progressText(title, fraction) : title
        case .modelFailed:
            return String(localized: "karaoke_ai_model_failed")
        case .preparing(let progress, let hold):
            if hold == .cooling { return String(localized: "karaoke_ai_cooling") }
            guard let progress, progress < 1 else { return String(localized: "karaoke_ai_preparing") }
            let title = String(localized: "karaoke_ai_separating")
            return showsProgress ? progressText(title, progress) : title
        case .songUnsupported:
            return String(localized: "karaoke_ai_unsupported_short")
        case .songFailed:
            return String(localized: "karaoke_ai_failed")
        }
    }

    /// 打开了却放着原唱时的短原因(Mac 那一行画灰时写在第二行)。
    static func unavailableReason(_ phase: KaraokeSingAlongPhase) -> String? {
        guard case .unavailable(let reason) = phase else { return nil }
        return shortReason(reason)
    }

    private static func shortReason(_ reason: KaraokeSingAlongAvailability) -> String? {
        switch reason {
        case .appleMusic, .unsupportedPlayback: String(localized: "karaoke_ai_unsupported_short")
        case .casting: String(localized: "playback_pitch_casting_unavailable")
        case .highFidelityOutput: String(localized: "eq_menu_high_fidelity_unavailable")
        case .spatialAudio: String(localized: "sing_along_spatial_audio_short")
        case .unsupportedSystem: String(localized: "sing_along_device_unsupported_short")
        case .available, .notApplicable: nil
        }
    }

    /// 子菜单 / 第二层里的说明:关着时说它是什么、打开要下多大的模型;放着原唱时说为什么。
    @MainActor
    static func notes(_ singAlong: KaraokeSingAlong) -> [String] {
        switch singAlong.menuPhase {
        case .off:
            var notes = [String(localized: "sing_along_hint")]
            switch singAlong.modelStatus {
            case .notDownloaded, .failed:
                notes.append(String(
                    format: String(localized: "karaoke_ai_download_on_enable_format"),
                    ByteCountFormatter.string(fromByteCount: KaraokeSeparationService.shared.modelDownloadBytes, countStyle: .file)
                ))
            case .unsupportedSystem:
                notes.append(String(localized: "sing_along_unavailable_system"))
            case .downloading, .ready:
                break
            }
            return notes
        case .unavailable(let reason):
            return message(reason).map { [$0] } ?? []
        case .downloadingModel, .preparing:
            return [String(localized: "sing_along_preparing_note")]
        case .modelFailed:
            return [singAlong.failureReason ?? String(localized: "karaoke_ai_model_failed")]
        case .songUnsupported:
            return [String(localized: "sing_along_unsupported_song")]
        case .songFailed:
            return [singAlong.failureReason.map {
                String(format: String(localized: "karaoke_ai_failed_format"), $0)
            } ?? String(localized: "karaoke_ai_failed")]
        case .yieldingToKaraoke, .idle, .aligning, .active:
            return []
        }
    }

    static func message(_ reason: KaraokeSingAlongAvailability) -> String? {
        switch reason {
        case .appleMusic: String(localized: "karaoke_unavailable_apple_music")
        case .casting: String(localized: "karaoke_unavailable_casting")
        case .highFidelityOutput: String(localized: "karaoke_unavailable_high_fidelity")
        case .spatialAudio: String(localized: "sing_along_unavailable_spatial_audio")
        case .unsupportedPlayback: String(localized: "sing_along_unavailable_playback")
        case .unsupportedSystem: String(localized: "sing_along_unavailable_system")
        case .available, .notApplicable: nil
        }
    }

    /// 高保真直通时给一键切到音效输出。
    static func offersEffectsOutput(_ phase: KaraokeSingAlongPhase) -> Bool {
        phase == .unavailable(.highFidelityOutput)
    }

    static func canRetry(_ phase: KaraokeSingAlongPhase) -> Bool {
        phase == .modelFailed || phase == .songFailed
    }

    static func mixTitle(_ mix: KaraokeSingAlongMix) -> String {
        let vocal = String(localized: "karaoke_vocals") + " " + mix.vocal.formatted(.percent.precision(.fractionLength(0)))
        let backing = String(localized: "karaoke_export_part_instrumental") + " " + mix.backing.formatted(.percent.precision(.fractionLength(0)))
        return vocal + " · " + backing
    }

    private static func progressText(_ title: String, _ fraction: Double) -> String {
        "\(title) \(min(1, max(0, fraction)).formatted(.percent.precision(.fractionLength(0))))"
    }
}
