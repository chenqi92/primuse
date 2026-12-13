#if os(macOS)
import SwiftUI

struct MacDirectHALOutputRows: View {
    @Environment(PlaybackSettingsStore.self) private var store
    let isHighFidelity: Bool

    var body: some View {
        @Bindable var s = store
        MacSTRow(
            String(localized: "coreaudio_direct_hal_title"),
            hint: AppServices.shared.playerService.audioEngine.coreAudioDirectHALHint(
                outputMode: s.outputMode,
                enabled: s.coreAudioDirectHALEnabled
            ),
            hintLineLimit: 3
        ) {
            MacSTToggle(isOn: $s.coreAudioDirectHALEnabled)
        }
        .settingsAnchor("playback.coreAudioDirectHAL")
        .disabled(!isHighFidelity)
    }
}
#endif
