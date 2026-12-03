import SwiftUI

struct PlaybackAudioOutputSection: View {
    @Environment(PlaybackSettingsStore.self) private var playbackSettings
    @Environment(AudioPlayerService.self) private var player: AudioPlayerService?
    let outputModeSelection: Binding<AudioOutputMode>

    var body: some View {
        @Bindable var settings = playbackSettings
        Section {
            Picker("audio_output_mode", selection: outputModeSelection) {
                ForEach(AudioOutputMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            .settingsAnchor("playback.outputMode")
            Toggle("output_sr_matching", isOn: Binding(
                get: { settings.outputMode == .highFidelity || settings.matchOutputSampleRate },
                set: { settings.matchOutputSampleRate = $0 }
            ))
            .settingsAnchor("playback.matchSampleRate")
            .disabled(settings.outputMode == .highFidelity)
            Picker("dsd_playback_mode", selection: $settings.dsdPlaybackMode) {
                ForEach(DSDPlaybackMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            .settingsAnchor("playback.dsdMode")
            if player?.needsHighFidelityDirectDSPOptIn == true {
                Button("output_mode_high_fidelity_dsp_optin_action") {
                    playbackSettings.confirmHighFidelityDirectDSP()
                }
            }
        } header: {
            SettingsInfoHeader("audio_output_section") {
                if settings.outputMode == .highFidelity {
                    Text(verbatim: AudioOutputMode.highFidelityExplanation)
                } else {
                    Text("output_mode_effects_desc")
                    Text("output_sr_matching_desc")
                }
            }
        } footer: {
            if let notice = player?.highFidelityDirectStatusNotice {
                Text(verbatim: notice)
            }
        }
    }
}
