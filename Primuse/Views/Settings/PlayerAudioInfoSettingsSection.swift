#if os(iOS)
import SwiftUI
import PrimuseKit

/// 「设置 › 播放器」里音频信息那一组:什么时候显示、标签样式、按档位着色、显示哪几部分(档位字、图标、
/// 分隔线右边的规格),再加均衡器与响度统一两枚标签的开关。打开时顶上有一行实时预览。
/// 这些键都随 iCloud 同步(`InterfaceLayoutSync`)、设置备份与扫码直传走。
struct PlayerAudioInfoSettingsSection: View {
    @AppStorage(PlayerAppearancePreferences.audioInfoModeKey)
    private var modeRawValue = PlayerAppearancePreferences.audioInfoModeByDefault.rawValue
    @AppStorage(PlayerAppearancePreferences.audioInfoTagStyleKey)
    private var tagStyleRawValue = NowPlayingAudioTagStyle.outlined.rawValue
    @AppStorage(PlayerAppearancePreferences.audioInfoShowsSymbolKey)
    private var showsSymbol = PlayerAppearancePreferences.audioInfoShowsSymbolByDefault
    @AppStorage(PlayerAppearancePreferences.audioInfoShowsTierKey)
    private var showsTier = PlayerAppearancePreferences.audioInfoShowsTierByDefault
    @AppStorage(PlayerAppearancePreferences.audioInfoTierColorsKey)
    private var usesTierColors = PlayerAppearancePreferences.audioInfoTierColorsByDefault
    @AppStorage(PlayerAppearancePreferences.audioInfoDetailModeKey)
    private var detailModeRawValue = NowPlayingAudioInfoDetailMode.specs.rawValue
    @AppStorage(PlayerAppearancePreferences.audioInfoShowsEqualizerKey)
    private var showsEqualizer = PlayerAppearancePreferences.audioInfoShowsEqualizerByDefault
    @AppStorage(PlayerAppearancePreferences.showsReplayGainBadgeKey)
    private var showsReplayGainBadge = PlayerAppearancePreferences.showsReplayGainBadgeByDefault

    var body: some View {
        Section {
            Picker(selection: mode) {
                ForEach(NowPlayingAudioInfoMode.allCases, id: \.self) { mode in
                    Text(LocalizedStringKey(mode.titleKey)).tag(mode)
                }
            } label: {
                SettingsInfoLabel("player_audio_info_title") {
                    Text("player_audio_info_footer")
                }
            }
            .settingsAnchor("appearance.audioInfo")
            if mode.wrappedValue != .off {
                NowPlayingAudioTagPreviewRow(
                    style: tagStyle.wrappedValue,
                    showsSymbol: showsSymbol,
                    showsTier: showsTier,
                    usesTierColors: usesTierColors,
                    detailMode: detailMode.wrappedValue
                )
                Picker("player_audio_info_style_title", selection: tagStyle) {
                    ForEach(NowPlayingAudioTagStyle.allCases, id: \.self) { style in
                        Text(LocalizedStringKey(style.titleKey)).tag(style)
                    }
                }
                Toggle(isOn: $usesTierColors) {
                    SettingsInfoLabel("player_audio_info_tier_colors") {
                        Text("player_audio_info_tier_colors_footer")
                    }
                }
                Toggle("player_audio_info_shows_tier", isOn: $showsTier)
                Toggle("player_audio_info_shows_symbol", isOn: $showsSymbol)
                Picker(selection: detailMode) {
                    ForEach(NowPlayingAudioInfoDetailMode.allCases, id: \.self) { detail in
                        Text(LocalizedStringKey(detail.titleKey)).tag(detail)
                    }
                } label: {
                    SettingsInfoLabel("player_audio_info_detail_title") {
                        Text("player_audio_info_detail_footer")
                    }
                }
            }
            Toggle(isOn: $showsEqualizer) {
                SettingsInfoLabel("player_audio_info_show_equalizer") {
                    Text("player_audio_info_show_equalizer_footer")
                }
            }
            .settingsAnchor("appearance.audioInfoEqualizer")
            Toggle("rg_show_badge", isOn: $showsReplayGainBadge)
                .settingsAnchor("appearance.replayGainBadge")
                .accessibilityIdentifier("replayGain.badgeToggle")
        }
    }

    private var mode: Binding<NowPlayingAudioInfoMode> {
        Binding(
            get: { PlayerAppearancePreferences.audioInfoMode(rawValue: modeRawValue) },
            set: { modeRawValue = $0.rawValue }
        )
    }

    private var tagStyle: Binding<NowPlayingAudioTagStyle> {
        Binding(
            get: { .resolved(rawValue: tagStyleRawValue) },
            set: { tagStyleRawValue = $0.rawValue }
        )
    }

    private var detailMode: Binding<NowPlayingAudioInfoDetailMode> {
        Binding(
            get: { .resolved(rawValue: detailModeRawValue) },
            set: { detailModeRawValue = $0.rawValue }
        )
    }
}

/// 一行实时预览:Hi-Res、无损、杜比全景声三枚示例标签,和播放页走同一套组合规则
/// (`NowPlayingAudioTagBadgePolicy`)与同一个标签视图,改了样式、着色或显示的部分一眼看得出来。
struct NowPlayingAudioTagPreviewRow: View {
    let style: NowPlayingAudioTagStyle
    let showsSymbol: Bool
    let showsTier: Bool
    let usesTierColors: Bool
    let detailMode: NowPlayingAudioInfoDetailMode

    private struct Sample {
        let quality: AudioQuality
        let spec: String?
        let dolbyAtmos: Bool
    }

    private static let samples = [
        Sample(quality: .hiRes, spec: "24/96", dolbyAtmos: false),
        Sample(quality: .lossless, spec: "16/44.1", dolbyAtmos: false),
        Sample(quality: .lossless, spec: nil, dolbyAtmos: true),
    ]

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Self.samples.indices, id: \.self) { index in
                tag(for: Self.samples[index])
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("audioInfo.preview")
    }

    @ViewBuilder
    private func tag(for sample: Sample) -> some View {
        let resolved = NowPlayingAudioTagBadgePolicy.resolve(
            showsAudio: true,
            showsSymbol: showsSymbol,
            showsTier: showsTier,
            detailMode: detailMode,
            showsEqualizerBadge: false,
            quality: sample.quality,
            isTranscoded: false,
            qualityLabel: sample.dolbyAtmos ? nil : sample.quality.displayName,
            specDetail: sample.spec,
            dolbyAtmosLabel: sample.dolbyAtmos ? PMString(AudioVariant.dolbyAtmos.localizationKey) : nil,
            activeEqualizerName: nil
        )
        if sample.dolbyAtmos {
            NowPlayingAudioTag(
                symbol: resolved.spatialSymbol,
                title: resolved.spatialTitle,
                tagStyle: style,
                tint: tint(.spatial)
            )
        } else {
            NowPlayingAudioTag(
                symbol: resolved.audioSymbol,
                title: resolved.audioTitle,
                detail: resolved.audioDetail,
                tagStyle: style,
                tint: tint(.tone(for: sample.quality, isTranscoded: false))
            )
        }
    }

    private func tint(_ tone: NowPlayingAudioTagTone) -> Color {
        usesTierColors ? tone.tinted(.secondary) : .secondary
    }
}
#endif
