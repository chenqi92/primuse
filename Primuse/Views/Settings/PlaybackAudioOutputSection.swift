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
            OutputDeviceGlyphRows()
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

/// 画输出设备图标用的两项全局默认（蓝牙、AirPlay）。播放页几处设备图标都从这里取，设置一改一起变。
struct OutputDeviceGlyphDefaults: DynamicProperty {
    @AppStorage(PlayerAppearancePreferences.airPlayBluetoothGlyphKey)
    var bluetooth = EQOutputDevice.BluetoothGlyphPreference.automatic
    @AppStorage(EQOutputDevice.AirPlayGlyphPreference.storageKey)
    var airPlay = EQOutputDevice.AirPlayGlyphPreference.automatic

    @MainActor
    func symbol(for device: EQOutputDevice) -> String? {
        device.playerSymbolName(bluetoothPreference: bluetooth, airPlayPreference: airPlay)
    }
}

/// 播放页预览里的输出设备图标。预览只有一台假想的设备，蓝牙和 AirPlay 却各有一项默认：刚改了哪项就画哪项，
/// 还没改过时画已经指定过的那项。
struct OutputDeviceGlyphPreview: View {
    /// 没打开「AirPlay 按钮显示当前设备」时，键上就是系统那颗。
    var showsDevice = true
    private let defaults = OutputDeviceGlyphDefaults()
    @State private var showsAirPlay: Bool?

    var body: some View {
        let drawsAirPlay = showsAirPlay ?? (defaults.bluetooth == .automatic && defaults.airPlay != .automatic)
        let symbol = drawsAirPlay ? defaults.airPlay.previewSymbolName : defaults.bluetooth.previewSymbolName
        Image(systemName: showsDevice ? symbol : "airplayaudio")
            .onChange(of: defaults.bluetooth) { _, _ in showsAirPlay = false }
            .onChange(of: defaults.airPlay) { _, _ in showsAirPlay = true }
    }
}

#if os(iOS)
/// 「AirPlay 设备图标」和各台设备自己的图标。第一行是所有 AirPlay 设备共用的默认，一直都在，不看此刻连着什么；
/// 下面几行是连着的、或上次连过的那台设备，单独选过就按自己的画，选「跟随默认」就听上面那行的。
struct OutputDeviceGlyphRows: View {
    @Environment(AudioPlayerService.self) private var player: AudioPlayerService?
    private let defaults = OutputDeviceGlyphDefaults()
    private let glyphs = BluetoothOutputGlyphs.shared

    var body: some View {
        OutputGlyphPicker(title: "player_airplay_output_glyph_title", selection: defaults.$airPlay)
            .accessibilityIdentifier("playback.defaultAirPlayGlyph")
        if let airPlay = glyphs.adjustableAirPlay {
            OutputGlyphPicker(title: "player_airplay_output_glyph_title", device: airPlay.device, selection: Binding(
                get: { airPlay.selection },
                set: { glyphs.selectAirPlay($0, for: airPlay.device) }
            ))
            .accessibilityIdentifier("playback.currentAirPlayGlyph")
        }
        if let device = player?.equalizerService.currentOutputDevice, let selection = glyphs.selection(for: device) {
            OutputGlyphPicker(title: "player_airplay_bluetooth_glyph_title", device: device, selection: Binding(
                get: { glyphs.selection(for: device) ?? selection },
                set: { EQOutputDeviceMonitor.selectBluetoothGlyph($0, for: device) }
            ))
            .accessibilityIdentifier("playback.currentBluetoothGlyph")
        }
        if let airPods = glyphs.adjustableAirPods {
            OutputGlyphPicker(title: "player_airplay_airpods_glyph_title", device: airPods.device, selection: Binding(
                get: { airPods.selection },
                set: { glyphs.selectAirPods($0, for: airPods.device) }
            ))
            .accessibilityIdentifier("playback.currentAirPodsGlyph")
        }
    }
}

private protocol OutputGlyphChoice: Hashable, CaseIterable where AllCases == [Self] {
    static var automatic: Self { get }
    var titleKey: String { get }
    var previewSymbolName: String { get }
}

/// 一行图标选择。带 `device` 的是某台设备自己的，下面写着设备名，自动那项叫「跟随默认」。
private struct OutputGlyphPicker<Choice: OutputGlyphChoice>: View {
    let title: LocalizedStringKey
    var device: EQOutputDevice?
    let selection: Binding<Choice>

    var body: some View {
        Picker(selection: selection) {
            ForEach(Choice.allCases, id: \.self) { option in
                if option == .automatic {
                    Text(device == nil ? "player_airplay_bluetooth_glyph_auto" : "ai_route_follow_default").tag(option)
                } else {
                    Label(LocalizedStringKey(option.titleKey), systemImage: option.previewSymbolName).tag(option)
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let device {
                    Text(verbatim: device.eqDisplayName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .id(device?.id)
    }
}

extension EQOutputDevice.BluetoothGlyphPreference: OutputGlyphChoice {}

extension EQOutputDevice.AirPlayGlyphPreference: OutputGlyphChoice {
    fileprivate var titleKey: String {
        switch self {
        case .automatic: "player_airplay_bluetooth_glyph_auto"
        case .speaker: "player_airplay_bluetooth_glyph_speaker"
        case .tv: "tv_remote_tv"
        }
    }
}

extension EQOutputDevice.AirPodsGlyphPreference: OutputGlyphChoice {
    fileprivate var titleKey: String {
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
