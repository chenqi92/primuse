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

extension KaraokeSingAlongText {
    static func mixTitle(_ mix: KaraokeSingAlongMix) -> String {
        let vocal = String(localized: "karaoke_vocals") + " " + mix.vocal.formatted(.percent.precision(.fractionLength(0)))
        let backing = String(localized: "karaoke_export_part_instrumental") + " " + mix.backing.formatted(.percent.precision(.fractionLength(0)))
        return vocal + " · " + backing
    }
}
