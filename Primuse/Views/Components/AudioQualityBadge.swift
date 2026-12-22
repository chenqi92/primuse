import SwiftUI
import PrimuseKit

/// 播放页上标出这首歌来自哪个音乐源用的图标与名字。
struct NowPlayingSourceLabel: Equatable {
    let iconName: String
    let name: String
}

/// 播放页的小标签:默认是细描边的小牌,单色,跟两端的时间数字同一灰阶 —— 默认不用音质色,
/// 免得一块橙色在整页低饱和的灰里跳出来(「按档位着色」打开时才换成各档的柔和色,见
/// `NowPlayingAudioTagTone`)。「Hi-Res ▏24/96」这种前后两截的,粗的一截是等级,细的一截是规格,
/// 中间一道细竖线。底子的画法见 `NowPlayingAudioTagBackground`。
struct NowPlayingAudioTag: View {
    var symbol: String? = nil
    var title: String? = nil
    var detail: String? = nil
    var tagStyle: NowPlayingAudioTagStyle = .outlined
    let tint: Color
    var pulsesSymbol = false
    /// 这个值一变,符号轻轻弹一下(换歌时)。nil 不弹;减弱动态效果时调用方传 nil。
    var symbolBounceTrigger: String? = nil

    var body: some View {
        HStack(spacing: 4) {
            if let symbol {
                Image(systemName: symbol)
                    .imageScale(.small)
                    .symbolEffect(.pulse, options: .repeating, isActive: pulsesSymbol)
                    .symbolEffect(.bounce.byLayer, options: .nonRepeating, value: symbolBounceTrigger)
            }
            if let title {
                Text(verbatim: title)
                    .fontWeight(.semibold)
            }
            if title != nil, detail != nil {
                Capsule()
                    .fill(tint.opacity(0.45))
                    .frame(width: 1, height: 8)
                    .accessibilityHidden(true)
            }
            if let detail {
                Text(verbatim: detail)
                    .fontWeight(.medium)
            }
        }
        .font(.caption2.monospacedDigit())
        .lineLimit(1)
        .padding(.horizontal, NowPlayingAudioTagBackground.horizontalPadding(for: tagStyle))
        .padding(.vertical, 2)
        .foregroundStyle(tint)
        .modifier(NowPlayingAudioTagBackground(style: tagStyle, tint: tint))
    }
}

/// 进度条下、两个时间中间那组标签:音质(带规格简写),版面底下没有状态行时再加来源
/// (不止一个音乐源时)。起播前在 iCloud 云盘下载时整组换成下载提示。
///
/// 轻点打开「音频信息」小卡:等级、完整规格、实际输出的采样率与来源。放不下两枚时只留音质那枚。
struct NowPlayingAudioTagRow: View {
    let song: Song
    /// 按设置的档位要不要标音质;有声内容不标。
    let showsAudio: Bool
    let isDownloadingFromICloud: Bool
    var iCloudDownloadProgress: Double? = nil
    let source: NowPlayingSourceLabel?
    /// 来源要不要也挂成一枚标签。有底部状态行的版面把来源写在那一行,这里只在小卡里列出。
    var showsSourceTag = true
    /// 输出设备此刻的采样率(Hz),拿不到为 0。
    let outputSampleRate: Double
    /// 输出采样率是否由当前无线或内置设备固定决定,应用无法改写。
    var outputRateIsSystemManaged = false
    /// Apple Music 目录曲由系统播放器出声,输出采样率说不准,卡片里不写。
    let allowsOutputDetail: Bool
    /// 这次播放的取流计划:服务端转码时标签和信息卡按收到的流写,原文件规格只作附注。
    var transcodePlan: SourceTranscodePlan = .original
    var vivid: AV3APlaybackInfo? = nil
    var replayGain: ReplayGainPlaybackInfo = .init(enabled: false)
    var showsReplayGain = true
    /// 生效中的均衡器预设名（未开启、高保真直通或 Apple Music 模式时为 nil）。
    var activeEqualizerName: String? = nil
    /// 均衡器开启但被当前输出模式旁路（高保真直通）时用于详情卡提示。
    var bypassedEqualizerName: String? = nil
    /// 高保真直通下启用了 64 位处理或因格式不支持回退时的实时信号链提示。
    var highFidelitySignalNotice: String? = nil
    /// macOS 独占模式此刻生效中（包括在音效模式下显式开启）。
    var isExclusiveOutputActive = false
    let tint: Color
    var quickActions: (() -> NowPlayingAudioActions)? = nil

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
    private var showsEqualizerBadge = PlayerAppearancePreferences.audioInfoShowsEqualizerByDefault
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var showsDetails = false
    #if os(iOS)
    @State private var pendingDestination: (() -> Void)?
    @State private var inspection: TrackInspectionRequest?
    #endif

    /// 来源名与均衡器名最宽到这里,再长就截断。
    static let sourceMaxWidth: CGFloat = 96
    static let equalizerMaxWidth: CGFloat = 88

    private var tagStyle: NowPlayingAudioTagStyle {
        .resolved(rawValue: tagStyleRawValue)
    }

    private var detailMode: NowPlayingAudioInfoDetailMode {
        .resolved(rawValue: detailModeRawValue)
    }

    /// 图标与颜色按这一档(Apple Music 的曲目按它提供的档位)。
    private var displayQuality: AudioQuality {
        NowPlayingAudioTagBadgePolicy.displayQuality(for: song)
    }

    /// 杜比全景声单独一枚,只给 Apple Music 目录曲(见 `NowPlayingAudioTagBadgePolicy.showsDolbyAtmos`)。
    private var dolbyAtmosLabel: String? {
        NowPlayingAudioTagBadgePolicy.showsDolbyAtmos(
            sourceID: song.sourceID,
            audioVariants: song.audioVariants,
            isTranscoded: transcodedStream != nil
        ) ? PMString(AudioVariant.dolbyAtmos.localizationKey) : nil
    }

    private var resolvedBadges: NowPlayingAudioTagBadgePolicy.Resolved {
        NowPlayingAudioTagBadgePolicy.resolve(
            showsAudio: showsAudio,
            showsSymbol: showsSymbol,
            showsTier: showsTier,
            detailMode: detailMode,
            showsEqualizerBadge: showsEqualizerBadge,
            quality: displayQuality,
            isTranscoded: transcodedStream != nil,
            qualityLabel: qualityLabel,
            specDetail: tagDetail,
            dolbyAtmosLabel: dolbyAtmosLabel,
            activeEqualizerName: activeEqualizerName
        )
    }

    /// 「按档位着色」打开时换成这一档的柔和色,关着时就是传进来的灰阶。
    private func toneTint(_ tone: NowPlayingAudioTagTone) -> Color {
        usesTierColors ? tone.tinted(tint) : tint
    }

    /// 换歌时音质符号轻轻弹一下;减弱动态效果时不弹。
    private var symbolBounceTrigger: String? {
        reduceMotion ? nil : song.id
    }
    #if DEBUG
    /// 取证用:启动时带 `PRIMUSE_DEBUG_AUDIO_INFO_OUTPUT=1` 就一出现便打开信息卡。
    private static let debugOpensDetails =
        ProcessInfo.processInfo.environment["PRIMUSE_DEBUG_AUDIO_INFO_OUTPUT"] == "1"
    #endif

    var body: some View {
        ZStack {
            if isDownloadingFromICloud {
                NowPlayingAudioTag(
                    symbol: "icloud.and.arrow.down",
                    title: UbiquitousPlaybackDownloadPolicy.formattedDownloadStatus(
                        baseText: String(localized: "playback_icloud_downloading"),
                        progress: iCloudDownloadProgress
                    ),
                    tagStyle: tagStyle,
                    tint: tint,
                    pulsesSymbol: true
                )
                .accessibilityElement(children: .combine)
                .transition(.opacity)
            } else if audioTag != nil || spatialTag != nil || equalizerTag != nil || replayGainTag != nil
                        || taggedSource != nil {
                Button { showsDetails = true } label: {
                    tags
                        // 牌子只有 17pt 高,命中区往下补到够手指点;上面紧挨着进度条,不往上补。
                        .padding(.horizontal, 6)
                        .padding(.top, 3)
                        .padding(.bottom, 10)
                        .contentShape(Rectangle())
                        .padding(.horizontal, -6)
                        .padding(.top, -3)
                        .padding(.bottom, -10)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: accessibilityText))
                .accessibilityHint(Text("now_playing_audio_info_hint"))
                .accessibilityIdentifier("nowPlaying.audioInfo")
                // 往上弹,盖在进度条与歌名上,不挡下面的播放键。
                .popover(isPresented: $showsDetails, arrowEdge: .bottom) {
                    detailsPopover
                        .presentationCompactAdaptation(.popover)
                        // 「播放页始终用深色」时气泡连同底一起深色。
                        .playerPresentationColorScheme()
                }
                .transition(.opacity)
            }
        }
        #if os(iOS)
        .sheet(item: $inspection) { item in
            TrackInspectionScreen(request: item) { inspection = nil }
        }
        .onChange(of: song.id) { showsDetails = false }
        .onChange(of: song.sourceID) { showsDetails = false }
        #endif
        .pmAnimation(.trackChange, value: song.id)
        .pmAnimation(.control, value: isDownloadingFromICloud)
        #if DEBUG
        .task {
            guard Self.debugOpensDetails else { return }
            try? await Task.sleep(for: .seconds(1))
            showsDetails = true
        }
        #endif
    }

    /// 窄屏或大字号下优先保留响度状态与核心音质/均衡器标签,完整音质仍可点开查看。杜比全景声那一枚
    /// 跟在音质后面,放不下时先让出来。
    private var tags: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                audioTag
                spatialTag
                equalizerTag
                replayGainTag
                sourceTag
            }
            if audioTag != nil || spatialTag != nil || equalizerTag != nil || replayGainTag != nil {
                HStack(spacing: 6) {
                    audioTag
                    spatialTag
                    equalizerTag
                    replayGainTag
                }
            }
            if audioTag != nil || spatialTag != nil {
                HStack(spacing: 6) {
                    audioTag
                    spatialTag
                }
            }
            if audioTag != nil || equalizerTag != nil {
                HStack(spacing: 6) {
                    audioTag
                    equalizerTag
                }
            }
            if audioTag != nil || replayGainTag != nil {
                HStack(spacing: 6) {
                    audioTag
                    replayGainTag
                }
            }
            if let replayGainTag {
                replayGainTag
            } else if let audioTag {
                audioTag
            } else if let spatialTag {
                spatialTag
            } else if let equalizerTag {
                equalizerTag
            } else {
                sourceTag
            }
        }
        // 用进度条留出的可用宽度选布局，避免标签自身的小数宽度在二次测量时因舍入误判溢出。
        .frame(maxWidth: .infinity)
    }

    private var audioTag: AnyView? {
        let resolved = resolvedBadges
        guard resolved.hasAudioTag else { return nil }
        let tag = NowPlayingAudioTag(
            symbol: resolved.audioSymbol,
            title: resolved.audioTitle,
            detail: resolved.audioDetail,
            tagStyle: tagStyle,
            tint: toneTint(.tone(for: displayQuality, isTranscoded: transcodedStream != nil)),
            symbolBounceTrigger: symbolBounceTrigger
        )
        if detailMode == .equalizer, resolved.audioDetail != nil {
            return AnyView(NowPlayingWidthCap(maxWidth: 180) { tag })
        }
        return AnyView(tag)
    }

    /// 杜比全景声:通用空间音频符号加文字,不放杜比的标志。
    private var spatialTag: NowPlayingAudioTag? {
        let resolved = resolvedBadges
        guard resolved.hasSpatialTag else { return nil }
        return NowPlayingAudioTag(
            symbol: resolved.spatialSymbol,
            title: resolved.spatialTitle,
            tagStyle: tagStyle,
            tint: toneTint(.spatial),
            symbolBounceTrigger: symbolBounceTrigger
        )
    }

    private var equalizerTag: AnyView? {
        guard let name = resolvedBadges.separateEqualizerName else { return nil }
        return AnyView(
            NowPlayingWidthCap(maxWidth: Self.equalizerMaxWidth) {
                NowPlayingAudioTag(
                    symbol: "slider.horizontal.3",
                    title: nil,
                    detail: name,
                    tagStyle: tagStyle,
                    tint: tint
                )
            }
        )
    }

    private var taggedSource: NowPlayingSourceLabel? {
        showsSourceTag ? source : nil
    }

    private var replayGainTag: ReplayGainBadge? {
        guard showsReplayGain, replayGain.showsBadge else { return nil }
        return ReplayGainBadge(info: replayGain, song: song, tint: tint)
    }

    @ViewBuilder
    private var sourceTag: some View {
        if let source = taggedSource {
            NowPlayingWidthCap(maxWidth: Self.sourceMaxWidth) {
                NowPlayingAudioTag(symbol: source.iconName, title: nil, detail: source.name, tagStyle: tagStyle, tint: tint)
            }
        }
    }

    @ViewBuilder
    private var detailsPopover: some View {
        #if os(iOS)
        ViewThatFits(in: .vertical) {
            detailsCard
            ScrollView { detailsCard }
                .scrollBounceBehavior(.basedOnSize)
        }
        .frame(width: 300)
        .onDisappear {
            let open = pendingDestination
            pendingDestination = nil
            open?()
        }
        #else
        detailsCard
        #endif
    }

    private var detailsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: transcodedStream != nil
                 ? String(localized: "now_playing_audio_transcoded")
                 : qualityLabel ?? song.audioQuality.displayName)
                .font(.headline)
            if !specText.isEmpty {
                Text(verbatim: specText)
                    .font(.subheadline.monospacedDigit())
            }
            if transcodedStream != nil, !originalSpecText.isEmpty {
                Text(verbatim: String(format: String(localized: "now_playing_audio_original_file"), originalSpecText))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if let outputText {
                Text(verbatim: outputText)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if let highFidelitySignalNotice, !highFidelitySignalNotice.isEmpty {
                Label {
                    Text(verbatim: highFidelitySignalNotice)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "waveform")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            if isExclusiveOutputActive {
                Label {
                    Text("now_playing_exclusive_output_active")
                } icon: {
                    Image(systemName: "lock.fill")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            if let activeEqualizerName, !activeEqualizerName.isEmpty {
                Label {
                    Text(verbatim: activeEqualizerName)
                } icon: {
                    Image(systemName: "slider.horizontal.3")
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            } else if let bypassedEqualizerName, !bypassedEqualizerName.isEmpty {
                Label {
                    Text(verbatim: String(format: String(localized: "now_playing_audio_eq_bypassed"), bypassedEqualizerName))
                } icon: {
                    Image(systemName: "slider.horizontal.3")
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
            if let source {
                Label {
                    Text(verbatim: source.name)
                } icon: {
                    Image(systemName: source.iconName)
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
            #if os(iOS)
            TrackInspectionButton(song: song) { request in
                pendingDestination = { inspection = request }
                showsDetails = false
            }
            .font(.subheadline.weight(.medium))
            .buttonStyle(.borderless)
            if let actions = quickActions?(), actions.isCurrent {
                NowPlayingAudioActionButtons(actions: actions) { destination in
                    pendingDestination = destination
                    showsDetails = false
                }
            }
            #endif
            ReplayGainDetailsSection(info: replayGain, song: song, dividerPadding: 4)
        }
        .lineLimit(1)
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(width: 300, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var transcodedStream: NowPlayingAudioInfoTextPolicy.TranscodedStream? {
        NowPlayingAudioInfoTextPolicy.transcodedStream(plan: transcodePlan, sourceSampleRate: song.sampleRate)
    }

    /// Apple Music 曲目标它提供的档位;其余按音质等级,有损的不写等级。转码流是有损的,不写。
    private var qualityLabel: String? {
        if transcodedStream != nil { return nil }
        if let variants = song.audioVariants, !variants.isEmpty {
            return variants.bestLosslessTier.map { PMString($0.localizationKey) }
        }
        return song.audioQuality == .standard ? nil : song.audioQuality.displayName
    }

    private var tagDetail: String? {
        if let transcodedStream { return transcodedStream.tagDetail }
        return NowPlayingAudioInfoTextPolicy.tagDetail(
            formatName: song.codecFormat.displayName,
            sampleRate: song.sampleRate,
            bitDepth: song.qualityBitDepth,
            bitRate: song.bitRate,
            isDSD: song.audioQuality == .dsd,
            isLossless: song.audioQuality != .standard
        )
    }

    private var specText: String {
        if let transcodedStream { return transcodedStream.specParts.joined(separator: " · ") }
        return originalSpecText
    }

    /// 原文件的规格;转码时写在附注里。
    private var originalSpecText: String {
        if let vivid, transcodedStream == nil { return vivid.source }
        var parts = NowPlayingAudioInfoTextPolicy.specParts(
            formatName: song.codecFormat.displayName,
            sampleRate: song.sampleRate,
            bitDepth: song.qualityBitDepth,
            bitRate: song.bitRate,
            isDSD: song.audioQuality == .dsd
        )
        if song.audioVariants?.offersDolbyAtmos == true {
            parts.append(PMString(AudioVariant.dolbyAtmos.localizationKey))
        }
        return parts.joined(separator: " · ")
    }

    private var outputText: String? {
        let layout = transcodedStream == nil ? vivid?.output : nil
        guard allowsOutputDetail,
              let output = NowPlayingAudioInfoTextPolicy.output(
                sourceSampleRate: transcodedStream.map(\.sampleRate) ?? song.sampleRate,
                outputSampleRate: outputSampleRate,
                outputRateIsSystemManaged: outputRateIsSystemManaged
              ) else { return layout }
        let format: String
        switch output.match {
        case .matched: format = String(localized: "now_playing_audio_output_matched")
        case .resampled: format = String(localized: "now_playing_audio_output_resampled")
        case .systemManaged: format = String(localized: "now_playing_audio_output_device_managed")
        case .sourceUnknown: format = String(localized: "now_playing_audio_output_plain")
        }
        return [layout, String(format: format, output.rateText)].compactMap { $0 }.joined(separator: " · ")
    }

    private var accessibilityText: String {
        var parts: [String] = []
        let resolved = resolvedBadges
        if resolved.hasAudioTag {
            // 档位字关掉、只剩图标时,读屏照样念出档位。
            parts.append(contentsOf: [resolved.audioTitle ?? qualityLabel, resolved.audioDetail].compactMap { $0 })
        }
        if resolved.hasSpatialTag, let dolbyAtmosLabel {
            parts.append(dolbyAtmosLabel)
        }
        if let eqName = resolved.separateEqualizerName {
            parts.append(eqName)
        }
        if let taggedSource { parts.append(taggedSource.name) }
        if replayGainTag != nil {
            parts.append(String(localized: "replay_gain"))
            parts.append(String(localized: replayGain.isActive ? "rg_status_active" : "rg_status_original"))
        }
        return parts.joined(separator: ", ")
    }
}

@MainActor
struct NowPlayingAudioActions {
    let song: Song
    let player: AudioPlayerService
    let sources: SourcesStore
    let manager: SourceManager
    let album: Album?
    let artists: [Artist]
    let openAlbum: (Album) -> Void
    let openArtist: ((Artist) -> Void)?

    var isCurrent: Bool {
        player.currentSong?.id == song.id && player.currentSong?.sourceID == song.sourceID
            && !player.isLiveRadio && !player.currentItemIsSpokenWord
    }

    var qualities: [StreamQualityPreference] {
        guard isCurrent, !player.isAppleMusicMode, !player.isSystemAudioPlaybackActive, !player.isCastingMode,
              let source = sources.source(id: song.sourceID), source.isEnabled, !source.isDeleted,
              manager.supportsUserAdaptiveStreamQuality(for: song, source: source),
              !manager.isAdaptiveTranscodeRejected(songID: song.id, format: player.playbackSettings.streamTranscodeFormat)
        else { return [] }
        let choices = StreamQualityPreference.allCases.filter { option in
            option == .original || AdaptiveStreamQualityPolicy.plan(
                wifiPreference: option, cellularPreference: option, isExpensive: false, isConstrained: false,
                formatIsLossless: song.codecFormat.isLossless, formatRequiresCompleteLocalFile: false,
                sourceBitRateKbps: song.bitRate, fileSize: song.fileSize, duration: song.duration
            ).isTranscode
        }
        return choices.count > 1 ? choices : []
    }

    func select(_ quality: StreamQualityPreference, cellular: Bool) async {
        guard cellular == SourceManager.isCellularStreamQualityActive(), qualities.contains(quality) else { return }
        await player.applyStreamQualityPreference(quality)
    }

    var albumDestination: (() -> Void)? {
        guard let album else { return nil }
        return { if isCurrent { openAlbum(album) } }
    }

    func artistDestination(_ artist: Artist) -> () -> Void {
        { if isCurrent { openArtist?(artist) } }
    }
}

#if os(iOS)
struct NowPlayingAudioActionButtons: View {
    let actions: NowPlayingAudioActions
    let dismiss: ((() -> Void)?) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    private var row: AnyLayout {
        typeSize >= .xxLarge ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 6))
    }

    var body: some View {
        let choices = actions.qualities
        let hasArtist = actions.openArtist != nil && !actions.artists.isEmpty
        if !choices.isEmpty || actions.album != nil || hasArtist {
            VStack(spacing: 6) {
                Divider().padding(.vertical, 4)
                if !choices.isEmpty {
                    qualityButtons(choices)
                }
                if actions.album != nil || hasArtist {
                    row {
                        if let open = actions.albumDestination {
                            Button { dismiss(open) } label: {
                                Label("go_to_album", systemImage: "square.stack")
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityIdentifier("nowPlaying.audioInfo.album")
                        }
                        if hasArtist {
                            artistButton.accessibilityIdentifier("nowPlaying.audioInfo.artist")
                        }
                    }
                }
            }
            .buttonStyle(.plain)
            .font(.subheadline.weight(.medium))
            .multilineTextAlignment(.center)
            .lineLimit(nil)
        }
    }

    @ViewBuilder
    private func qualityButtons(_ choices: [StreamQualityPreference]) -> some View {
        let cellular = SourceManager.isCellularStreamQualityActive()
        let preference = actions.player.activeStreamQualityPreference
        let selected = choices.contains(preference) ? preference : .original
        HStack {
            Text("streaming_quality_section")
            Spacer(minLength: 4)
            Text(cellular ? "streaming_quality_cellular" : "streaming_quality_wifi")
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        qualityButton(.original, selected: selected, cellular: cellular)
        ForEach(Array(stride(from: 1, to: choices.count, by: 2)), id: \.self) { index in
            row {
                qualityButton(choices[index], selected: selected, cellular: cellular)
                if index + 1 < choices.count {
                    qualityButton(choices[index + 1], selected: selected, cellular: cellular)
                }
            }
        }
    }

    private func qualityButton(
        _ option: StreamQualityPreference, selected: StreamQualityPreference, cellular: Bool
    ) -> some View {
        let active = option == selected
        return Button {
            dismiss(nil)
            Task { await actions.select(option, cellular: cellular) }
        } label: {
            HStack(spacing: 4) {
                if active { Image(systemName: "checkmark").accessibilityHidden(true) }
                Text(verbatim: option.displayName).monospacedDigit()
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .background((active ? Color.accentColor : Color.secondary).opacity(active ? 0.18 : 0.1),
                        in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("nowPlaying.audioInfo.\(option.rawValue)")
    }

    private var artistLabel: some View {
        Label("go_to_artist", systemImage: "music.mic")
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
    }

    @ViewBuilder
    private var artistButton: some View {
        if actions.artists.count > 1 {
            Menu {
                ForEach(actions.artists) { artist in
                    Button(artist.name) { dismiss(actions.artistDestination(artist)) }
                }
            } label: { artistLabel }
        } else if let artist = actions.artists.first {
            Button { dismiss(actions.artistDestination(artist)) } label: { artistLabel }
        }
    }
}
#endif

/// 给孩子的宽度封顶:不管外面给多宽 —— 包括 `ViewThatFits` 问理想尺寸的时候 —— 都只给它
/// 这么宽,文字自己截断。`.frame(maxWidth:)` 在问理想尺寸时不封顶,来源名会把标签撑出去。
private struct NowPlayingWidthCap: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(capped(proposal)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: capped(ProposedViewSize(bounds.size)))
    }

    private func capped(_ proposal: ProposedViewSize) -> ProposedViewSize {
        ProposedViewSize(width: min(proposal.width ?? maxWidth, maxWidth), height: proposal.height)
    }
}

/// 有声书版面最下面那行:「MP3 · 44.1kHz │ 家里的 NAS」。音乐的播放页改用进度条下的标签,
/// 见 `NowPlayingAudioTagRow`。
///
/// 格式与来源是同一行淡色小字,中间一道细竖线分开;放不下时先截来源名。行高固定:换歌时
/// 规格长短、下载提示进出都不改变高度。
struct NowPlayingFooterInfoRow: View {
    let song: Song
    /// 设置里关掉音频信息时只留来源。
    let showsAudioDetail: Bool
    /// 起播前正在从 iCloud 云盘下载这首歌:音频信息那段换成下载提示。
    let isDownloadingFromICloud: Bool
    var iCloudDownloadProgress: Double? = nil
    /// 不止一个音乐源时才标来源。
    let source: NowPlayingSourceLabel?
    /// 输出设备此刻的采样率(Hz),拿不到为 0。
    let outputSampleRate: Double
    /// 服务端转码时按收到的流写格式与码率。
    var transcodePlan: SourceTranscodePlan = .original
    let infoColor: Color
    /// 来源比音频信息再淡一档。
    let sourceColor: Color
    /// 下载提示比常驻信息醒目一档。
    let noticeColor: Color

    static let height: CGFloat = 24

    var body: some View {
        HStack(spacing: 8) {
            if showsAudioSegment {
                // 下载提示与音频信息在 ZStack 里互换,交叉淡入时两支叠在一起,不把来源推来推去。
                ZStack {
                    if isDownloadingFromICloud {
                        downloadNotice
                            .transition(.opacity)
                    } else if let briefText {
                        Text(verbatim: briefText)
                            .foregroundStyle(infoColor)
                            .contentTransition(.opacity)
                            .transition(.opacity)
                    }
                }
                .layoutPriority(1)
            }
            if let source {
                if showsAudioSegment {
                    Capsule()
                        .fill(sourceColor.opacity(0.8))
                        .frame(width: 1, height: 10)
                        .accessibilityHidden(true)
                }
                HStack(spacing: 3) {
                    Image(systemName: source.iconName)
                        .imageScale(.small)
                    Text(verbatim: source.name)
                        .contentTransition(.opacity)
                }
                .foregroundStyle(sourceColor)
                .accessibilityElement(children: .combine)
            }
        }
        .font(.caption2.monospacedDigit())
        .lineLimit(1)
        .frame(height: Self.height)
        .pmAnimation(.trackChange, value: song.id)
        .pmAnimation(.control, value: isDownloadingFromICloud)
    }

    private var showsAudioSegment: Bool {
        isDownloadingFromICloud || (showsAudioDetail && briefText != nil)
    }

    /// 一个字都不写时(来源关了或只有一个源、音频信息也关了),版面不放这一行。
    var hasContent: Bool {
        showsAudioSegment || source != nil
    }

    private var downloadNotice: some View {
        HStack(spacing: 4) {
            Image(systemName: "icloud.and.arrow.down")
                .symbolEffect(.pulse, options: .repeating)
            Text(verbatim: UbiquitousPlaybackDownloadPolicy.formattedDownloadStatus(
                baseText: String(localized: "playback_icloud_downloading"),
                progress: iCloudDownloadProgress
            ))
        }
        .foregroundStyle(noticeColor)
        .accessibilityElement(children: .combine)
    }

    /// 格式,再加采样率(输出被重采样时写成「44.1 → 48 kHz」)。
    private var briefText: String? {
        var parts: [String] = []
        let stream = NowPlayingAudioInfoTextPolicy.transcodedStream(plan: transcodePlan, sourceSampleRate: song.sampleRate)
        let format = stream?.formatName ?? song.codecFormat.displayName
        if !format.isEmpty, format != "—" { parts.append(format) }
        if let stream { parts.append("\(stream.bitRateKbps)kbps") }
        if let rate = OutputSampleRateTextPolicy.text(
            sourceSampleRate: stream.map(\.sampleRate) ?? song.sampleRate,
            outputSampleRate: outputSampleRate
        ) {
            parts.append(rate)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
