#if os(macOS)
import SwiftUI

struct MacExclusiveOutputSettingsRows: View {
    @Environment(PlaybackSettingsStore.self) private var store
    @Environment(AudioPlayerService.self) private var player: AudioPlayerService?

    private var exclusiveOutputHint: String {
        if player?.needsExclusiveOutputInEffectsOptIn == true {
            return String(localized: "exclusive_output_effects_optin_notice")
        }
        if store.exclusiveOutputEnabled,
           let reason = AppServices.shared.playerService.audioEngine.exclusiveOutputStatus.fallbackDescription {
            return reason
        }
        return Lz("While playing, other apps and alerts can't use the device and its bit depth follows each song; released when paused")
    }

    var body: some View {
        MacSTRow(Lz("Exclusive Output Device"), hint: exclusiveOutputHint, hintLineLimit: 3) {
            MacSTToggle(isOn: Binding(
                get: { store.exclusiveOutputEnabled },
                set: {
                    store.exclusiveOutputEnabled = $0
                    store.confirmExclusiveOutputInEffects()
                }
            ))
        }
        .settingsAnchor("playback.exclusiveOutput")
        if player?.needsExclusiveOutputInEffectsOptIn == true {
            MacSTRow(String(localized: "exclusive_output_effects_optin_action")) {
                Button(String(localized: "enable")) {
                    store.confirmExclusiveOutputInEffects()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
    }
}
#endif
