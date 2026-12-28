import PrimuseKit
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
                snapshot: settings.outputMode == .highFidelity || settings.matchOutputSampleRate,
                set: { settings.matchOutputSampleRate = $0 }
            ))
            .settingsAnchor("playback.matchSampleRate")
            .disabled(settings.outputMode == .highFidelity)
            Picker("dsd_playback_mode", selection: $settings.dsdPlaybackMode) {
                ForEach(DSDPlaybackMode.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            .settingsAnchor("playback.dsdMode")
            #if os(iOS)
            CurrentBluetoothGlyphPicker()
            #endif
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

#if os(iOS)
struct CurrentBluetoothGlyphPicker: View {
    @Environment(AudioPlayerService.self) private var player: AudioPlayerService?
    private let glyphs = BluetoothOutputGlyphs.shared

    var body: some View {
        if let player, player.castingRenderer == nil,
           let device = player.equalizerService.currentOutputDevice {
            if let selection = glyphs.selection(for: device) {
                Picker(selection: Binding(
                    get: { glyphs.selection(for: device) ?? selection },
                    set: { choice in
                        guard player.castingRenderer == nil else { return }
                        EQOutputDeviceMonitor.selectBluetoothGlyph(choice, for: device)
                    }
                )) {
                    ForEach(EQOutputDevice.BluetoothGlyphPreference.allCases, id: \.self) { option in
                        if option == .automatic {
                            Text("ai_route_follow_default").tag(option)
                        } else {
                            Label(LocalizedStringKey(option.titleKey), systemImage: option.previewSymbolName).tag(option)
                        }
                    }
                } label: {
                    deviceLabel(titleKey: "player_airplay_bluetooth_glyph_title", deviceName: device.eqDisplayName)
                }
                .id(device.id)
                .accessibilityIdentifier("playback.currentBluetoothGlyph")
            } else if let selection = glyphs.airPodsSelection(for: device) {
                Picker(selection: Binding(
                    get: { glyphs.airPodsSelection(for: device) ?? selection },
                    set: { choice in
                        guard player.castingRenderer == nil else { return }
                        EQOutputDeviceMonitor.selectAirPodsGlyph(choice, for: device)
                    }
                )) {
                    ForEach(EQOutputDevice.AirPodsGlyphPreference.allCases, id: \.self) { option in
                        if option == .automatic {
                            Text("ai_route_follow_default").tag(option)
                        } else {
                            Label(LocalizedStringKey(option.titleKey), systemImage: option.previewSymbolName).tag(option)
                        }
                    }
                } label: {
                    deviceLabel(titleKey: "player_airplay_airpods_glyph_title", deviceName: device.eqDisplayName)
                }
                .id(device.id)
                .accessibilityIdentifier("playback.currentAirPodsGlyph")
            } else if let selection = glyphs.airPlaySelection(for: device) {
                Picker(selection: Binding(
                    get: { glyphs.airPlaySelection(for: device) ?? selection },
                    set: { choice in
                        guard player.castingRenderer == nil else { return }
                        EQOutputDeviceMonitor.selectAirPlayGlyph(choice, for: device)
                    }
                )) {
                    ForEach(EQOutputDevice.AirPlayGlyphPreference.allCases, id: \.self) { option in
                        if option == .automatic {
                            Text("ai_route_follow_default").tag(option)
                        } else {
                            Label(LocalizedStringKey(option.titleKey), systemImage: option.previewSymbolName).tag(option)
                        }
                    }
                } label: {
                    deviceLabel(titleKey: "player_airplay_output_glyph_title", deviceName: device.eqDisplayName)
                }
                .id(device.id)
                .accessibilityIdentifier("playback.currentAirPlayGlyph")
            }
        }
    }

    private func deviceLabel(titleKey: LocalizedStringKey, deviceName: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(titleKey)
            Text(verbatim: deviceName)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}

private extension EQOutputDevice.AirPlayGlyphPreference {
    var titleKey: String {
        switch self {
        case .automatic: "ai_route_follow_default"
        case .speaker: "player_airplay_bluetooth_glyph_speaker"
        case .tv: "tv_remote_tv"
        }
    }
}

private extension EQOutputDevice.AirPodsGlyphPreference {
    var titleKey: String {
        switch self {
        case .automatic: "ai_route_follow_default"
        case .gen1Or2: "player_airplay_airpods_gen1_2"
        case .gen3: "player_airplay_airpods_gen3"
        case .gen4: "player_airplay_airpods_gen4"
        case .pro: "player_airplay_airpods_pro"
        case .max: "player_airplay_airpods_max"
        }
    }
}
#endif
